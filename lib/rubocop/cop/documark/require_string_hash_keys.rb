# frozen_string_literal: true

require 'rubocop'

module RuboCop
  module Cop
    module Documark
      # Requires string keys for hash data and hash-style access.
      # Intentional symbol-key APIs can be documented with an inline disable.
      class RequireStringHashKeys < Base
        MSG = 'Use a string key for application hash data.'

        def on_hash(node)
          # Keyword arguments are represented as hash nodes too, but are not
          # application hash keys and must retain Ruby's keyword syntax.
          return unless node.loc.begin&.source == '{'

          node.pairs.each do |pair|
            next unless pair.key.sym_type?

            add_offense(pair.key)
          end
        end

        def on_send(node)
          return unless node.method?(:[]) && node.arguments.one?

          key = node.first_argument
          add_offense(key) if key.sym_type?
        end
      end
    end
  end
end
