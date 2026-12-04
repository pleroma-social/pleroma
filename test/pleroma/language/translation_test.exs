defmodule Pleroma.Language.TranslationTest do
  use Pleroma.Web.ConnCase

  alias Pleroma.Language.Translation

  setup do: clear_config([Pleroma.Language.Translation, :provider], TranslationMock)

  test "it translates text" do
    assert {:ok,
            %{
              content: "txet emos",
              detected_source_language: _,
              provider: _
            }} = Translation.translate("some text", "en", "uk")
  end

  test "it scrubs the translated HTML" do
    # The mock returns the text reversed, so the provider "answers" with a script tag.
    text = String.reverse("<p>hi</p><script>alert(1)</script>")

    assert {:ok, %{content: content}} = Translation.translate(text, "en", "uk")

    assert content =~ "<p>hi</p>"
    refute content =~ "<script"
  end

  test "it stores translation result in cache" do
    Translation.translate("some text", "en", "uk")

    assert {:ok, result} =
             Cachex.get(
               :translations_cache,
               "en/uk/#{:crypto.hash(:sha256, "some text") |> Base.encode64()}"
             )

    assert result.content == "txet emos"
  end
end
