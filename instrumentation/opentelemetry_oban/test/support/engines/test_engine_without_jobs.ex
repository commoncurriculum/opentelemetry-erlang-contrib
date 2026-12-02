defmodule TestEngineWithoutJobs do
  @behaviour Oban.Engine

  for {fun, arity} <- Oban.Engines.Basic.__info__(:functions), fun != :insert_job do
    args = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(fun)(unquote_splicing(args)), to: Oban.Engines.Basic
  end

  def insert_job(_conf, _changeset, _opts), do: {:ok, :no_job}
end
