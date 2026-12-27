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

    def self.backport(source, path, entries)
      parsed = Prism.parse(source)
      raise "Cannot parse released suite: #{path}" unless parsed.errors.empty?

      recipes = entries.to_h { |entry| [[entry.fetch('owner'), entry.fetch('name')], entry] }
      replacements = []
      collect_headers(parsed.value, nil, recipes, replacements)
      result = source.b
      replacements.sort_by(&:first).reverse_each do |start, length, header|
        result[start, length] = header.b
      end
      raise "Invalid wrapped release suite: #{path}" unless Prism.parse(result).errors.empty?

      result.force_encoding(source.encoding)
    end

    def self.collect_headers(node, owner, recipes, replacements)
      return unless node

      if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        part = node.constant_path.slice.delete_prefix('::')
        owner = part.include?('::') ? part : [owner, part].compact.join('::')
        collect_headers(node.body, owner, recipes, replacements)
      elsif node.is_a?(Prism::DefNode)
        entry = recipes[[owner, node.name.to_s]]
        return unless entry && !node.receiver

        raise "Cannot wrap parameterized history method #{owner}##{node.name}" if node.parameters

        first = node.def_keyword_loc.start_offset
        last = node.name_loc.end_offset
        replacements << [first, last - first, entry.fetch('header')]
      else
        node.compact_child_nodes.each { |child| collect_headers(child, owner, recipes, replacements) }
      end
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
        profile = keywords['replay']
        workflows = keywords.fetch('workflows')
        unless (!profile || profile.is_a?(Prism::SymbolNode)) && workflows.is_a?(Prism::ArrayNode)
          raise "History recipes need literal profile/workflow names: #{path}:#{node.location.start_line}"
        end

        names = workflows.elements.map do |element|
          raise "History workflow names must be literal strings: #{path}" unless element.is_a?(Prism::StringNode)

          element.unescaped
        end

        result << {
          'owner' => owner, 'name' => name.unescaped,
          'replay' => profile.is_a?(Prism::SymbolNode) ? profile.unescaped : 'default',
          'workflows' => names, 'file' => path,
          'line' => node.location.start_line, 'header' => node.location.slice.lines.take(
            node.block.opening_loc.start_line - node.location.start_line + 1
          ).join.rstrip
        }
      else
        node.compact_child_nodes.each { |child| visit(child, owner, path, result) }
      end
    end
  end
end
