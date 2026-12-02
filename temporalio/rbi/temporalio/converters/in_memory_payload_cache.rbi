# typed: true

class Temporalio::Converters::InMemoryPayloadCache < Temporalio::Converters::PayloadCache
  extend T::Sig

  DEFAULT_MAX_TOTAL_BYTES = T.let(T.unsafe(nil), Integer)
  DEFAULT_MAX_ENTRIES = T.let(T.unsafe(nil), Integer)

  sig { params(max_total_bytes: Integer, max_entries: Integer).void }
  def initialize(max_total_bytes: T.unsafe(nil), max_entries: T.unsafe(nil)); end
end
