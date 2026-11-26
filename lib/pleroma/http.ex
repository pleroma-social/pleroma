# Pleroma: A lightweight social networking server
# Copyright © 2017-2022 Pleroma Authors <https://pleroma.social/>
# SPDX-License-Identifier: AGPL-3.0-only

defmodule Pleroma.HTTP do
  @moduledoc """
    Wrapper for `Tesla.request/2`.
  """

  alias Pleroma.HTTP.AdapterHelper
  alias Pleroma.HTTP.Guard
  alias Pleroma.HTTP.Request
  alias Pleroma.HTTP.RequestBuilder, as: Builder
  alias Tesla.Client
  alias Tesla.Env

  require Logger

  @type t :: __MODULE__
  @type method() :: :get | :post | :put | :delete | :head

  @doc """
  Performs GET request.

  See `Pleroma.HTTP.request/5`
  """
  @spec get(Request.url() | nil, Request.headers(), keyword()) ::
          nil | {:ok, Env.t()} | {:error, any()}
  def get(url, headers \\ [], options \\ [])
  def get(nil, _, _), do: nil
  def get(url, headers, options), do: request(:get, url, "", headers, options)

  @spec head(Request.url(), Request.headers(), keyword()) :: {:ok, Env.t()} | {:error, any()}
  def head(url, headers \\ [], options \\ []), do: request(:head, url, "", headers, options)

  @doc """
  Performs POST request.

  See `Pleroma.HTTP.request/5`
  """
  @spec post(Request.url(), Tesla.Env.body(), Request.headers(), keyword()) ::
          {:ok, Env.t()} | {:error, any()}
  def post(url, body, headers \\ [], options \\ []),
    do: request(:post, url, body, headers, options)

  @doc """
  Builds and performs http request.

  # Arguments:
  `method` - :get, :post, :put, :delete, :head
  `url` - full url
  `body` - request body
  `headers` - a keyworld list of headers, e.g. `[{"content-type", "text/plain"}]`
  `options` - custom, per-request middleware or adapter options.
    `allow_private: true` lets the request reach a private address; only for a URL built from
    admin config, never one a user or a remote server supplied (`Pleroma.HTTP.Guard`).

  # Returns:
  `{:ok, %Tesla.Env{}}` or `{:error, error}`

  """
  @spec request(method(), Request.url(), Tesla.Env.body(), Request.headers(), keyword()) ::
          {:ok, Env.t()} | {:error, any()}
  def request(method, url, body, headers, options) when is_binary(url) do
    uri = URI.parse(url)
    # Every request is guarded unless its URL comes from admin config.
    {allow_private, options} = Keyword.pop(options || [], :allow_private, false)

    if allow_private == true do
      # The exemption covers this URL's origin only; a redirect elsewhere is checked.
      guard =
        case Guard.parse_url(uri) do
          {:ok, uri} -> Guard.exempt(uri)
          _ -> Guard.exempt_url(url)
        end

      request_with_adapter(method, url, body, headers, uri, options, guard)
    else
      with {:ok, uri} <- Guard.parse_url(uri) do
        guard = {:guarded, Guard.policy_fingerprint()}
        request_with_adapter(method, url, body, headers, uri, options, guard)
      end
    end
  end

  defp request_with_adapter(method, url, body, headers, uri, options, guard) do
    adapter_opts =
      uri
      |> AdapterHelper.options(options)
      |> Keyword.put(:guard_policy, guard)

    options = Keyword.merge(options, guard_policy: guard, adapter: adapter_opts)
    params = options[:params] || []
    request = build_request(method, headers, options, url, body, params)

    adapter = Application.get_env(:tesla, :adapter)

    extra_middleware = options[:tesla_middleware] || []

    client = Tesla.client(adapter_middlewares(adapter, extra_middleware), adapter)

    maybe_limit(
      fn ->
        request(client, request)
      end,
      adapter,
      adapter_opts
    )
    |> drop_partial_body()
  end

  # Hackney 4.9 returns the bytes read before the peer closed. No caller wants
  # them, and callers that cache errors would keep them.
  defp drop_partial_body({:error, {:closed, body}}) when is_binary(body), do: {:error, :closed}
  defp drop_partial_body(result), do: result

  @spec request(Client.t(), keyword()) :: {:ok, Env.t()} | {:error, any()}
  def request(client, request), do: Tesla.request(client, request)

  defp build_request(method, headers, options, url, body, params) do
    Builder.new()
    |> Builder.method(method)
    |> Builder.headers(headers)
    |> Builder.opts(options)
    |> Builder.url(url)
    |> Builder.add_param(:body, :body, body)
    |> Builder.add_param(:query, :query, params)
    |> Builder.convert_to_keyword()
  end

  @prefix Pleroma.Gun.ConnectionPool
  defp maybe_limit(fun, Tesla.Adapter.Gun, opts) do
    ConcurrentLimiter.limit(:"#{@prefix}.#{opts[:pool] || :default}", fun)
  end

  defp maybe_limit(fun, _, _) do
    fun.()
  end

  defp adapter_middlewares(Tesla.Adapter.Gun, extra_middleware) do
    default_middleware() ++
      [Pleroma.Tesla.Middleware.ConnectionPool] ++
      extra_middleware
  end

  defp adapter_middlewares(Tesla.Adapter.Hackney, extra_middleware),
    do: rollback_middlewares(extra_middleware, proxy: :hackney)

  defp adapter_middlewares({Tesla.Adapter.Finch, _opts}, extra_middleware),
    do: rollback_middlewares(extra_middleware)

  defp adapter_middlewares(Tesla.Adapter.Finch, extra_middleware),
    do: rollback_middlewares(extra_middleware)

  defp adapter_middlewares(_, extra_middleware) do
    # A lot of tests are written expecting unencoded URLs
    # and the burden of fixing that is high. Also it makes
    # them hard to read. Tests will opt-in when we want to validate
    # the encoding is being done correctly.
    cond do
      Pleroma.Config.get(:env) == :test and Pleroma.Config.get(:test_url_encoding) ->
        default_middleware()

      Pleroma.Config.get(:env) == :test ->
        # Emulate redirects in test env, which are handled by adapters in other environments
        [Tesla.Middleware.FollowRedirects]

      true ->
        rollback_middlewares(extra_middleware)
    end
  end

  # Adapters that resolve for themselves check every hop before dispatch.
  defp rollback_middlewares(extra_middleware, guard_opts \\ []),
    do: default_middleware() ++ [{Pleroma.Tesla.Middleware.Guard, guard_opts}] ++ extra_middleware

  defp default_middleware,
    do: [
      Tesla.Middleware.FollowRedirects,
      Pleroma.Tesla.Middleware.EncodeUrl,
      Pleroma.Tesla.Middleware.MaxBody
    ]
end
