# SPDX-FileCopyrightText: 2019 ash_postgres contributors <https://github.com/ash-project/ash_postgres/graphs/contributors>
#
# SPDX-License-Identifier: MIT

defmodule AshPostgres.MixRollbackTest do
  @moduledoc false
  use ExUnit.Case, async: false

  defmodule UnstartedRepo do
    @moduledoc false
    use AshPostgres.Repo,
      otp_app: :ash_postgres,
      warn_on_missing_ash_functions?: false

    def min_pg_version do
      %Version{major: 14, minor: 0, patch: 0}
    end

    def all_tenants do
      send(:ash_postgres_mix_rollback_test, {:all_tenants, query!("SELECT 1").rows})
      []
    end
  end

  setup do
    Process.register(self(), :ash_postgres_mix_rollback_test)

    Application.put_env(
      :ash_postgres,
      UnstartedRepo,
      Application.get_env(:ash_postgres, AshPostgres.TestNoSandboxRepo)
    )

    on_exit(fn ->
      Application.delete_env(:ash_postgres, UnstartedRepo)
    end)

    :ok
  end

  describe "ash_postgres.rollback --tenants" do
    test "starts the repo before calling all_tenants/0" do
      refute Process.whereis(UnstartedRepo)

      Mix.Task.rerun("ash_postgres.rollback", ["--tenants", "-r", inspect(UnstartedRepo)])

      assert_received {:all_tenants, [[1]]}
      refute Process.whereis(UnstartedRepo)
    end
  end
end
