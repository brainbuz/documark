# frozen_string_literal: true

require 'json'
require 'minitest/autorun'
require 'open3'

class RubocopCustomCopTest < Minitest::Test
  def test_reports_symbol_hash_keys_and_access_but_not_keyword_arguments
    stdout, stderr, status = run_rubocop(symbol_key_source)

    assert status.exitstatus == 1, stderr
    offenses = JSON.parse(stdout).fetch('files').first.fetch('offenses')
    custom_offenses = offenses.count do |offense|
      offense.fetch('cop_name') == 'Documark/RequireStringHashKeys'
    end
    assert_equal 2, custom_offenses
  end

  def test_inline_disable_documents_an_intentional_symbol_key_api
    source = <<~RUBY
      # frozen_string_literal: true

      Rake::Task[:test] # rubocop:disable Documark/RequireStringHashKeys -- Rake task lookup uses symbols
    RUBY
    stdout, stderr, status = run_rubocop(source)

    assert status.success?, "#{stdout}\n#{stderr}"
    offenses = JSON.parse(stdout).fetch('files').first.fetch('offenses')
    assert_empty offenses
  end

  private

  def symbol_key_source
    "data = { title: 'Example' }\ntitle = data[:title]\nparse(chomp: true)\n"
  end

  def run_rubocop(source)
    Open3.capture3(
      'bundle', 'exec', 'rubocop', '--only', 'Documark/RequireStringHashKeys', '--format', 'json', '--stdin',
      'custom_cop_fixture.rb', stdin_data: source
    )
  end
end
