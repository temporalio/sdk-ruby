# frozen_string_literal: true

require 'prism'

module HistoryTests
  module Declarations
    def self.scan(root)
      Dir.glob(File.join(root, '**/*_test.rb')).flat_map do |path|
        parse(File.binread(path), path)
      end
    end

    def self.parse(source, path)
      parsed = Prism.parse(source)
      raise "Cannot parse history declarations: #{path}" unless parsed.errors.empty?

      result = []
      visit(parsed.value, nil, path, result)
      result
    end

    def self.visit(node, owner, path, result)
      return unless node

      if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        part = node.constant_path.slice.delete_prefix('::')
        owner = part.include?('::') ? part : [owner, part].compact.join('::')
        visit(node.body, owner, path, result)
      elsif node.is_a?(Prism::DefNode)
        nil
      elsif node.is_a?(Prism::CallNode) && node.name == :history_test && node.block.is_a?(Prism::BlockNode)
        raise "History declaration has no arguments: #{path}" unless node.arguments

        arguments = node.arguments.arguments
        name = arguments.first
        raise "History test name must be a literal symbol: #{path}" unless name.is_a?(Prism::SymbolNode)

        # @type var keywords: Hash[String, Prism::node]
        keywords = {}
        arguments.each do |argument|
          next unless argument.is_a?(Prism::KeywordHashNode)

          argument.elements.each do |entry|
            unless entry.is_a?(Prism::AssocNode) && entry.key.is_a?(Prism::SymbolNode)
              raise "History recipe keys must be literal keywords: #{path}"
            end

            keywords[entry.key.unescaped] = entry.value
          end
        end
        factory = keywords['replay']
        unless (keywords.keys - %w[replay produces_history reason]).empty? && factory.is_a?(Prism::SymbolNode) &&
               /\Areplay_[a-z0-9_]+\z/.match?(factory.unescaped)
          raise "History tests must explicitly name a test-owned replay_ factory: #{path}:#{node.location.start_line}"
        end

        result << {
          'owner' => owner, 'name' => name.unescaped,
          'replay' => factory.unescaped, 'file' => path
        }
      else
        node.compact_child_nodes.each { |child| visit(child, owner, path, result) }
      end
    end
  end
end
