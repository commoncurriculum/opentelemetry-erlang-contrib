defmodule TestEngineThatFails do
  @behaviour Oban.Engine

  for {fun, arity} <- Oban.Engines.Basic.__info__(:functions),
      fun not in [:insert_job, :insert_all_jobs] do
    args = Macro.generate_arguments(arity, __MODULE__)
    defdelegate unquote(fun)(unquote_splicing(args)), to: Oban.Engines.Basic
  end

  def insert_job(_conf, _changeset, _opts), do: {:error, :boom}

  def insert_all_jobs(_conf, _changesets, _opts), do: {:error, :boom}
end
