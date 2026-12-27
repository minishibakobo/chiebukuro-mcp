require_relative 'test_helper'
require_relative '../lib/chiebukuro_mcp/query_tool'
require_relative '../lib/chiebukuro_mcp/query_with_clarification_tool'
require_relative '../lib/chiebukuro_mcp/semantic_search_tool'
require 'tempfile'

# 文が BLOB で入っている DB も、文として読める。
class TestBlobText < Test::Unit::TestCase
  CONTENT = '整備部隊の諸表'.freeze

  def setup
    @tmpfile = Tempfile.new(['blob_text', '.db'])
    @db_path = @tmpfile.path
    @tmpfile.close
    TestDbHelper.setup_db(@db_path)
    TestDbHelper.insert_memory(@db_path, CONTENT, '資料/一', StubEmbedder.new)
    db = SQLite3::Database.new(@db_path)
    db.execute('DROP TRIGGER IF EXISTS memories_au')
    db.execute('UPDATE memories SET content = CAST(content AS BLOB), source = CAST(source AS BLOB)')
    db.close
  end

  def teardown
    @tmpfile.unlink
  end

  def test_query
    rows = JSON.parse(ChiebukuroMcp::QueryTool.new(@db_path).call(sql: 'SELECT typeof(content) AS type, content FROM memories'))
    assert_equal [{ 'type' => 'blob', 'content' => CONTENT }], rows
  end

  def test_semantic_search_with_a_filter
    tool = ChiebukuroMcp::SemanticSearchTool.new(@db_path, embedder: StubEmbedder.new)
    rows = JSON.parse(tool.call(query: 'x', source_filter: '資料'))
    assert_equal [[CONTENT, '資料/一']], rows.map { |row| row.values_at('content', 'source') }
  end

  def test_query_with_clarification
    fields = [{ name: :limit, type: :integer, required: true, description: '件数' }]
    recipe = { name: 'all', label: '全部', description: '全部', sql: 'SELECT content FROM memories LIMIT :limit' }
    tool = ChiebukuroMcp::QueryWithClarificationTool.new(@db_path, field_definitions: fields)
    tool.define_singleton_method(:run_all) { |params| execute_query('全部', params, [recipe]) }
    assert_equal [{ 'content' => CONTENT }], JSON.parse(tool.run_all({ limit: 1 }))['rows']
  end

  # 文でない BLOB を、文のふりをして返さない。
  def test_bytes_that_are_not_text_are_refused
    assert_raise(JSON::GeneratorError) { ChiebukuroMcp::QueryTool.new(@db_path).call(sql: "SELECT x'ff00' AS bytes") }
  end
end
