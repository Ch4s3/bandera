defmodule Bandera.UsageDynamicRepoTest do
  # A host whose repo's pool runs under a name other than the repo module's names it with the persistence
  # `:dynamic_repo` option; the tracker then checks and queries that pool.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Bandera.Config
  alias Bandera.Gate
  alias Bandera.Store.Persistent.Ecto, as: EctoStore
  alias Bandera.Usage

  @pool :bandera_usage_dynamic_repo_test_pool

  @doc false
  @spec pool() :: atom()
  def pool, do: @pool

  setup do
    Bandera.TestRepo.query!("DELETE FROM bandera_usage")

    start_supervised!(%{
      id: @pool,
      start: {Bandera.TestRepo, :start_link, [[name: @pool]]},
      type: :supervisor
    })

    on_exit(fn ->
      Application.delete_env(:bandera, :persistence)
      Bandera.reload_config()
    end)

    :ok
  end

  defp persist(dynamic_repo) do
    Application.put_env(:bandera, :persistence,
      adapter: Bandera.Store.Persistent.Ecto,
      repo: Bandera.TestRepo,
      dynamic_repo: dynamic_repo
    )

    Bandera.reload_config()
  end

  test "GIVEN a dynamic_repo as {module, function, args} WHEN the Ecto adapter runs a call THEN it runs on that pool and the caller's own repo is put back" do
    persist({__MODULE__, :pool, []})

    assert Config.with_ecto_repo(Bandera.TestRepo, &Bandera.TestRepo.get_dynamic_repo/0) == @pool
    assert Bandera.TestRepo.get_dynamic_repo() == Bandera.TestRepo
  end

  test "GIVEN a dynamic_repo WHEN the Ecto adapter's call raises THEN the caller's own repo is still put back" do
    persist({__MODULE__, :pool, []})

    assert_raise RuntimeError, "boom", fn ->
      Config.with_ecto_repo(Bandera.TestRepo, fn -> raise "boom" end)
    end

    assert Bandera.TestRepo.get_dynamic_repo() == Bandera.TestRepo
  end

  test "GIVEN a dynamic_repo WHEN the Ecto store writes and reads a flag THEN each call goes to that pool" do
    Bandera.TestRepo.query!("DELETE FROM bandera_flags")

    # A name no pool runs under: a call that reaches the option raises, while the repo's own pool still runs.
    persist(:bandera_store_no_such_pool)

    assert_raise RuntimeError, ~r/could not lookup Ecto repo :bandera_store_no_such_pool/, fn ->
      EctoStore.put(:dynamic_repo_store_flag, Gate.new(:boolean, true))
    end

    persist({__MODULE__, :pool, []})
    {:ok, _flag} = EctoStore.put(:dynamic_repo_store_flag, Gate.new(:boolean, true))

    assert {:ok, %Bandera.Flag{gates: [%Gate{type: :boolean, enabled: true}]}} =
             EctoStore.get(:dynamic_repo_store_flag)

    assert Bandera.TestRepo.get_dynamic_repo() == Bandera.TestRepo
  end

  test "GIVEN a dynamic_repo naming a running pool WHEN the tracker flushes THEN it writes the history through that pool" do
    persist(fn -> @pool end)
    start_supervised!({Usage, flush_interval: 3600})

    :telemetry.execute([:bandera, :enabled?], %{}, %{flag_name: :dynamic_repo_flag})
    :ok = Usage.flush()

    assert %{rows: [[1]]} =
             Bandera.TestRepo.query!(
               "SELECT count(*) FROM bandera_usage WHERE flag_name = 'dynamic_repo_flag'"
             )
  end

  test "GIVEN a dynamic_repo naming no running pool WHEN the tracker starts and flushes THEN it writes nothing and warns once" do
    persist(:bandera_usage_no_such_pool)

    log =
      capture_log(fn ->
        start_supervised!({Usage, flush_interval: 3600})
        :telemetry.execute([:bandera, :enabled?], %{}, %{flag_name: :dynamic_repo_missing_flag})
        :ok = Usage.flush()
        :ok = Usage.flush()
      end)

    refute Usage.ready?()
    assert %{rows: [[0]]} = Bandera.TestRepo.query!("SELECT count(*) FROM bandera_usage")
    assert length(String.split(log, "Bandera.Usage found no running repo")) == 2
  end

  test "GIVEN a dynamic_repo function that raises WHEN the tracker starts and flushes THEN it stays up, writes nothing and warns once" do
    persist(fn -> raise "no pool yet" end)

    log =
      capture_log(fn ->
        pid = start_supervised!({Usage, flush_interval: 3600})
        :ok = Usage.flush()
        assert Process.alive?(pid)
      end)

    refute Usage.ready?()
    assert length(String.split(log, "Bandera.Usage found no running repo (nil)")) == 2
  end

  test "GIVEN no dynamic_repo WHEN the adapter runs a call THEN it uses the repo's own name, as before" do
    Application.put_env(:bandera, :persistence,
      adapter: Bandera.Store.Persistent.Ecto,
      repo: Bandera.TestRepo
    )

    Bandera.reload_config()

    assert Config.ecto_dynamic_repo() == nil

    assert Config.with_ecto_repo(Bandera.TestRepo, &Bandera.TestRepo.get_dynamic_repo/0) ==
             Bandera.TestRepo
  end
end
