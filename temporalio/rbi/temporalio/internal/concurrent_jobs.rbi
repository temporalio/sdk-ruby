# typed: true

class Temporalio::Internal::ConcurrentJobs
  extend T::Sig

  sig do
    type_parameters(:Result)
      .params(
        count: Integer,
        concurrency: Integer,
        spawn: T.proc.params(job: T.proc.void).void,
        on_failure: T.nilable(T.proc.void),
        job: T.proc.params(index: Integer).returns(T.type_parameter(:Result))
      )
      .returns(T::Array[T.type_parameter(:Result)])
  end
  def self.run(count, concurrency:, spawn:, on_failure: T.unsafe(nil), &job); end

  sig do
    params(
      count: Integer,
      on_failure: T.nilable(T.proc.void),
      job: T.proc.params(index: Integer).returns(Object)
    ).void
  end
  def initialize(count, on_failure, &job); end

  sig { params(concurrency: Integer, spawn: T.proc.params(job: T.proc.void).void).returns(T::Array[Object]) }
  def run(concurrency, spawn); end

  private

  sig { void }
  def help; end

  sig { params(index: T.nilable(Integer)).void }
  def run_jobs_from(index); end

  sig { returns(T.nilable(Integer)) }
  def take_next_index; end

  sig { returns(T.nilable(Integer)) }
  def locked_take_index; end

  sig { params(index: Integer).void }
  def run_job(index); end

  sig { returns(T.nilable(Exception)) }
  def first_error; end
end
