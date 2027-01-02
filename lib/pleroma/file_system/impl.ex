defmodule Pleroma.FileSystem.Impl do
  @behaviour Pleroma.FileSystem

  @impl true
  defdelegate rename(source, destination), to: File

  @impl true
  defdelegate cp(source, destination), to: File
end
