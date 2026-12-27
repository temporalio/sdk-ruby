# frozen_string_literal: true

require 'history/declarations'
require 'history/enrollment'
require 'history/factories'
require 'test'

class HistoryEnrollmentTest < Test
  def temporary_class(parent = Test, &body)
    # Anonymous fixture methods cannot be described by a single static Class block signature.
    # @type var body: untyped
    Class.new(parent, &body).tap { |owner| Minitest::Runnable.runnables.delete(owner) }
  end

  def test_ordinary_minitest_method_return_ensure_and_filter
    owner = temporary_class
    owner.class_eval(<<~RUBY, __FILE__, __LINE__ + 1)
      history_test :test_example, workflows: %w[SomeWorkflow] do
        return :ordinary_return
      ensure
        @ensured = true
      end
    RUBY
    instance = owner.new('test_example')
    assert_equal :ordinary_return, instance.test_example
    assert instance.instance_variable_get(:@ensured)
    assert_includes owner.runnable_methods, 'test_example'
    assert_equal ['test_example'], owner.runnable_methods.grep(/\Atest_example\z/)
    assert_equal %w[SomeWorkflow], owner.history_recipe(:test_example).fetch(:workflows)
    assert_equal :default, owner.history_recipe(:test_example).fetch(:replay)
  end

  def test_inheritance_and_ordinary_overrides_do_not_leak_enrollment
    base = temporary_class do
      history_test(:test_example, replay: :payload_codec, workflows: %w[SomeWorkflow]) { :base }
    end
    child = temporary_class(base)
    assert_equal base.history_recipe(:test_example), child.history_recipe(:test_example)
    child.class_eval do
      # @type self: Class
      define_method(:test_example) { :override }
    end
    assert_nil child.history_recipe(:test_example)
    base.class_eval do
      # @type self: Class
      define_method(:test_example) { :redefined }
    end
    assert_nil base.history_recipe(:test_example)
    anonymous = temporary_class do
      history_test(:test_anonymous, workflows: []) { :fixture }
    end
    assert_nil HistoryFactories.reference(anonymous, :test_anonymous)
  end

  def test_fiber_variants_and_cloud_annotations
    owner = temporary_class do
      also_run_all_tests_in_fiber
      exclude_from_cloud :requires_local_server, 'wrapper regression'
      history_test(:test_example, workflows: []) { assert true }
    end
    assert_equal :requires_local_server, owner.cloud_test_exclusion('test_example').reason
    return unless Temporalio::Internal::Bridge.fibers_supported

    assert_equal owner.history_recipe(:test_example), owner.history_recipe(:test_example_in_fiber)
    assert owner.cloud_test_exclusion('test_example_in_fiber')
    assert owner.new('test_example').run.passed?
    assert owner.new('test_example_in_fiber').run.passed?
  end

  def test_duplicate_and_invalid_declarations_are_rejected
    owner = temporary_class
    assert_raises(ArgumentError) { owner.history_test(:helper, workflows: []) { :unused } }
    assert_raises(ArgumentError) { owner.history_test(:test_missing_body, workflows: []) }
    owner.history_test(:test_example, workflows: []) { :ordinary }
    assert_raises(ArgumentError) { owner.history_test(:test_example, workflows: []) { :unused } }
  end

  def test_release_backport_uses_wrappers_without_changing_method_bodies
    wrapped = <<~RUBY
      module Example
        class Suite < Test
          history_test :test_example, replay: :payload_codec, workflows: %w[Workflow] do
            assert true
          end
        end
      end
    RUBY
    original = <<~RUBY
      # Non-ASCII prefix tests byte offsets: café.
      module Example
        class Suite < Test
          def test_example
            return :original
          ensure
            @original = true
          end
          def test_not_enrolled
            :untouched
          end
        end
      end
    RUBY
    declarations = HistoryTests::Declarations.parse(wrapped, 'suite.rb')
    annotated = HistoryTests::Declarations.backport(original, 'suite.rb', declarations)
    assert_includes annotated, "return :original\n"
    assert_includes annotated, "ensure\n      @original = true"
    assert_includes annotated, 'def test_not_enrolled'
    assert_equal(['test_example'], HistoryTests::Declarations.parse(annotated, 'suite.rb').map do |entry|
      entry['name']
    end)
    assert_equal annotated, HistoryTests::Declarations.backport(annotated, 'suite.rb', declarations)
  end
end
