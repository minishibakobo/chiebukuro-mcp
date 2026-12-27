require 'test/unit'
require 'sqlite3'
require 'sqlite_vec'
require 'timeout'
require_relative '../lib/embedder'
require_relative 'started_server'

# start_mcp.sh で起動し、設定の file から DB を読み、client と話す所まで通す。
class TestStart < Test::Unit::TestCase
  include StartedServer

  TEXTS = %w[abc 日本 cab].freeze
  RECIPE = ["INSERT INTO _sqlite_mcp_meta VALUES ('recipe', 'by_source', '記事を探す', NULL, 'SELECT content FROM memories WHERE source LIKE :source_like ORDER BY id LIMIT :limit', '記事')",
            "INSERT INTO _sqlite_mcp_meta VALUES ('clarification_field', 'source_like', '出どころ', '{\"type\":\"string\",\"required\":true,\"order\":1}', NULL, NULL)",
            "INSERT INTO _sqlite_mcp_meta VALUES ('clarification_field', 'limit', '件数', '{\"type\":\"integer\",\"required\":true,\"order\":2,\"default\":2}', NULL, NULL)"].freeze

  # model: ベクトルを作る model。record: DB に model を記録するか (古い DB には記録が無い)。
  def make_db(directory, name, model, record:)
    embedder = Embedder.new(model, cache: File.join(directory, 'cache/picoruby-mcp-server/models'))
    path = File.join(directory, "#{name}.db")
    db = SQLite3::Database.new(path)
    db.enable_load_extension(true)
    SqliteVec.load(db)
    db.execute('CREATE TABLE memories (id INTEGER PRIMARY KEY, content TEXT, source TEXT)')
    db.execute('CREATE VIRTUAL TABLE memories_vec USING vec0(memory_id INTEGER PRIMARY KEY, embedding FLOAT[768])')
    db.execute('CREATE TABLE _sqlite_mcp_meta (object_type TEXT, object_name TEXT, description TEXT, hints_json TEXT, recipe_sql TEXT, recipe_label TEXT)')
    RECIPE.each { |sql| db.execute(sql) }
    TEXTS.each_with_index do |text, index|
      db.execute('INSERT INTO memories VALUES (?, ?, ?)', [index + 1, text, 'test'])
      db.execute('INSERT INTO memories_vec(memory_id, embedding) VALUES (?, ?)', [index + 1, embedder.embed(text).pack('f*')])
    end
    Embedder.record_model(db, model) if record
    db.close
    query = embedder.embed_query('abc')
    @distances[name] = TEXTS.to_h { |text| [text, Math.sqrt(embedder.embed(text).zip(query).sum { |a, b| (a - b)**2 })] }
    [name, { path: path, description: name, semantic_search: {} }]
  end

  def configure(directory)
    @distances = {}
    databases = [make_db(directory, 'old', Embedder::LEGACY, record: false), make_db(directory, 'new', Embedder::DEFAULT, record: true)].to_h
    Dir.mkdir(File.join(directory, 'chiebukuro-mcp'))
    File.write(File.join(directory, 'chiebukuro-mcp/chiebukuro.json'), JSON.generate({ databases: databases }))
  end

  def content(reply) = JSON.parse(reply.dig('result', 'content', 0, 'text'))

  # 記録の無い DB は ruri-v3 で、記録のある DB はその model で探す。
  def test_each_db_is_searched_with_its_own_model
    replies, _, status = converse([tool('chiebukuro_semantic_search_old', { query: 'abc' }), tool('chiebukuro_semantic_search_new', { query: 'abc' }), tool('chiebukuro_semantic_search_old', { query: 'abc', limit: 1 })]) { |directory| configure(directory) }
    assert_equal 0, status.exitstatus
    %w[old new].each_with_index do |name, index|
      rows = content(replies[index])
      assert_equal @distances[name].sort_by(&:last).map(&:first), rows.map { |row| row['content'] }
      rows.each { |row| assert_in_delta @distances[name][row['content']], row['distance'], 1e-4 }
    end
    assert_not_in_delta @distances['old']['abc'], @distances['new']['abc'], 1e-3
    assert_equal ['abc'], content(replies[2]).map { |row| row['content'] }
  end

  def test_tools_resources_and_read_only_queries
    replies, errors, = converse([
      request('initialize', { protocolVersion: '2025-06-18', capabilities: {}, clientInfo: { name: 'test', version: '0' } }),
      request('tools/list'), request('resources/list'), request('resources/read', { uri: 'schema://old' }),
      tool('chiebukuro_query_old', { sql: 'SELECT content FROM memories ORDER BY id' }), tool('chiebukuro_query_old', { sql: 'DELETE FROM memories' })
    ]) { |directory| configure(directory) }
    names = replies[1].dig('result', 'tools').map { |tool| tool['name'] }
    assert_equal %w[old new].flat_map { |db| %w[query semantic_search explain_query query_with_clarification].map { |tool| "chiebukuro_#{tool}_#{db}" } } + ['chiebukuro_probe_capabilities'], names
    assert_equal %w[old new].flat_map { |db| %w[schema recipes hints].map { |kind| "#{kind}://#{db}" } }, replies[2].dig('result', 'resources').map { |resource| resource['uri'] }
    assert_match(/memories/, replies[3].dig('result', 'contents', 0, 'text'))
    assert_equal TEXTS, content(replies[4]).map { |row| row['content'] }
    assert_true replies[5].dig('result', 'isError')
    assert_equal ['chiebukuro_query_old'], errors.lines.select { |line| line.start_with?('{') }.map { |line| JSON.parse(line)['tool'] }
  end

  # server が処理の途中で client に聞き返し、答えを受けて続ける。
  def test_elicitation_goes_to_the_client_and_back
    asked = nil
    reply = nil
    in_copy(->(directory) { configure(directory) }) do |environment, command|
      Open3.popen2(environment, *command, chdir: '/', err: File::NULL) do |input, output, _process|
        # PicoRuby の gets は、文字の途中で途切れた入力を待てない。byte で読む。
        output.binmode
        send = ->(message) { input.puts(JSON.generate(message)) || input.flush }
        receive = -> { Timeout.timeout(20) { JSON.parse(output.gets) } }
        send.(request('initialize', { protocolVersion: '2025-06-18', capabilities: { elicitation: {} }, clientInfo: { name: 'test', version: '0' } }))
        receive.()
        send.({ jsonrpc: '2.0', method: 'notifications/initialized' })
        send.(request('tools/call', { name: 'chiebukuro_query_with_clarification_old', arguments: { intent: '記事を探す' } }, id: 7))
        asked = receive.()
        send.({ jsonrpc: '2.0', id: asked['id'], result: { action: 'accept', content: { source_like: 'te%' } } })
        reply = receive.()
      end
    end
    assert_equal 'elicitation/create', asked['method']
    assert_equal ['source_like'], asked.dig('params', 'requestedSchema', 'properties').keys
    assert_equal 7, reply['id']
    assert_equal %w[abc 日本], content(reply).fetch('rows').map { |row| row['content'] }
  end

  def test_without_picoruby
    replies, errors, status = converse([request('ping')], built: false)
    assert_equal [[], "ERROR: PicoRuby is not built. Run: rake runtime\n", 1], [replies, errors, status.exitstatus]
  end

  def test_without_the_config
    replies, errors, status = converse([request('ping')])
    assert_equal [[], 1], [replies, status.exitstatus]
    assert_match(/Config not found/, errors)
  end
end
