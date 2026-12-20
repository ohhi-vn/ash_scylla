# Copyright [2024] AshScylla Contributors
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.

defmodule AshScylla.Application do
  @moduledoc """
  Application callback for AshScylla.

  Creates the `:ash_scylla_repo_cache` ETS table used by `AshScylla.Repo`
  for prepared statement caching and repo configuration look-up.
  Starts the top-level `AshScylla.Supervisor`.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    _ =
      :ets.new(:ash_scylla_repo_cache, [:set, :public, :named_table, read_concurrency: true])

    children = []

    Supervisor.start_link(children, strategy: :one_for_one, name: AshScylla.Supervisor)
  end
end
