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
      factories = {}
      collect_factories(parsed.value, nil, factories)
      result.each do |entry|
        factory = factories[[entry.fetch('owner'), entry.fetch('replay')]]
        entry.merge!(factory) if factory
      end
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
      return [] unless node

      if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        part = node.constant_path.slice.delete_prefix('::')
        owner = part.include?('::') ? part : [owner, part].compact.join('::')
        matched = collect_headers(node.body, owner, recipes, replacements)
        local = matched.select { |entry| entry.fetch('owner') == owner }.uniq { |entry| entry.fetch('replay') }
        unless local.empty?
          indentation = node.end_keyword_loc.start_column + 2
          methods = local.map do |entry|
            code = entry.fetch('factory_source') do
              raise "Backport the explicitly shared factory support for #{owner}.#{entry.fetch('replay')}"
            end
            prefix = ' ' * entry.fetch('factory_indent')
            code.lines.map { |line| (' ' * indentation) + line.delete_prefix(prefix) }.join
          end.join("\n")
          position = node.end_keyword_loc.start_offset - node.end_keyword_loc.start_column
          replacements << [position, 0, "\n#{methods}\n"]
        end
        matched
      elsif node.is_a?(Prism::DefNode)
        entry = recipes[[owner, node.name.to_s]]
        return [] unless entry && !node.receiver

        raise "Cannot wrap parameterized history method #{owner}##{node.name}" if node.parameters

        first = node.def_keyword_loc.start_offset
        last = node.name_loc.end_offset
        replacements << [first, last - first, entry.fetch('header')]
        [entry]
      else
        node.compact_child_nodes.flat_map { |child| collect_headers(child, owner, recipes, replacements) }
      end
    end

    def self.collect_factories(node, owner, result)
      return unless node

      if node.is_a?(Prism::ClassNode) || node.is_a?(Prism::ModuleNode)
        part = node.constant_path.slice.delete_prefix('::')
        owner = part.include?('::') ? part : [owner, part].compact.join('::')
        collect_factories(node.body, owner, result)
      elsif node.is_a?(Prism::DefNode)
        return unless node.receiver.is_a?(Prism::SelfNode) && node.name.to_s.start_with?('replay_')

        raise "Replay factories must have no parameters: #{owner}.#{node.name}" if node.parameters

        indentation = node.location.start_column
        result[[owner, node.name.to_s]] = {
          'factory_source' => "#{' ' * indentation}#{node.location.slice}\n",
          'factory_indent' => indentation
        }
      else
        node.compact_child_nodes.each { |child| collect_factories(child, owner, result) }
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
        factory = keywords['replay']
        unless (keywords.keys - %w[replay produces_history reason]).empty? && factory.is_a?(Prism::SymbolNode) &&
               /\Areplay_[a-z0-9_]+\z/.match?(factory.unescaped)
          raise "History tests must explicitly name a test-owned replay_ factory: #{path}:#{node.location.start_line}"
        end

        result << {
          'owner' => owner, 'name' => name.unescaped,
          'replay' => factory.unescaped, 'file' => path,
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
