defmodule OpentelemetryPhoenix.ProcessUsage do
  @moduledoc false

  # What the calling process used for one piece of work: `start/0` when it begins, `stop/0` for the
  # span's attributes when it ends, both in the process doing it. BEAM keeps no peak heap, but a
  # heap only shrinks at a garbage collection, so the heap at the end is near the work's.

  @start_key {__MODULE__, :reductions}

  def start do
    {:reductions, reductions} = Process.info(self(), :reductions)
    Process.put(@start_key, reductions)
  end

  def stop do
    [reductions: reductions, garbage_collection_info: gc] =
      Process.info(self(), [:reductions, :garbage_collection_info])

    word_size = :erlang.system_info(:wordsize)

    attributes = %{
      "beam.process.heap.memory": (gc[:heap_block_size] + gc[:old_heap_block_size] + gc[:mbuf_size]) * word_size,
      "beam.process.heap.binary.memory": (gc[:bin_vheap_size] + gc[:bin_old_vheap_size]) * word_size
    }

    case Process.delete(@start_key) do
      nil -> attributes
      start -> Map.put(attributes, :"beam.process.reductions", reductions - start)
    end
  end
end
