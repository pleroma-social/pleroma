defmodule Pleroma.FileSystem do
  @callback rename(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
  @callback cp(Path.t(), Path.t()) :: :ok | {:error, File.posix()}
end
