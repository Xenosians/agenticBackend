defmodule ItsmBackend.Mail.Template do
  @moduledoc """
  Shared plain-text and email-safe HTML presentation for automated mail.

  Dynamic values are escaped and action links are limited to HTTP(S). The
  footer makes the automated, unmonitored-reply status clear in both formats.
  """

  alias ItsmBackend.RuntimeConfig

  @spec render(String.t(), String.t(), keyword()) :: {String.t(), String.t()}
  def render(title, body, opts \\ []) when is_binary(title) and is_binary(body) do
    product = RuntimeConfig.auth!().mail_from_name
    footer = "Automated message from #{product}. Replies are not monitored."
    action_label = Keyword.get(opts, :action_label)
    action_url = Keyword.get(opts, :action_url)

    text = String.trim(body) <> "\n\n" <> footer

    html = """
    <!doctype html>
    <html>
      <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <title>#{escape(title)}</title>
      </head>
      <body style="margin:0;padding:24px 12px;background:#0d0d0d;color:#ececec;font-family:Arial,Helvetica,sans-serif;">
        <table role="presentation" width="100%" cellspacing="0" cellpadding="0" border="0" style="width:100%;">
          <tr><td align="center">
            <table role="presentation" width="640" cellspacing="0" cellpadding="0" border="0"
              style="width:100%;max-width:640px;background:#121212;border:1px solid #2b2b2b;border-radius:12px;">
              <tr><td style="padding:28px 24px;">
                <div style="margin:0 0 8px;color:#a3a3a3;font-size:12px;font-weight:700;letter-spacing:.08em;text-transform:uppercase;">#{escape(product)}</div>
                <h1 style="margin:0 0 20px;color:#ececec;font-size:24px;line-height:1.3;">#{escape(title)}</h1>
                #{body_html(body)}
                #{action_html(action_label, action_url)}
                <p style="margin:28px 0 0;padding-top:16px;border-top:1px solid #2b2b2b;color:#a3a3a3;font-size:12px;line-height:1.6;">#{escape(footer)}</p>
              </td></tr>
            </table>
          </td></tr>
        </table>
      </body>
    </html>
    """

    {text, html}
  end

  defp body_html(body) do
    body
    |> String.split(~r/\n\s*\n/u, trim: true)
    |> Enum.map_join("\n", fn paragraph ->
      contents = paragraph |> escape() |> String.replace("\n", "<br>")

      "<p style=\"margin:0 0 14px;color:#d4d4d4;font-size:14px;line-height:1.65;\">#{contents}</p>"
    end)
  end

  defp action_html(label, url) when is_binary(label) and is_binary(url) do
    case URI.parse(url) do
      %URI{scheme: scheme, host: host} when scheme in ["http", "https"] and is_binary(host) ->
        """
        <p style="margin:24px 0 0;">
          <a href="#{escape(url)}" style="display:inline-block;padding:11px 16px;border-radius:8px;background:#e6e6e6;color:#111111;font-size:14px;font-weight:700;text-decoration:none;">#{escape(label)}</a>
        </p>
        """

      _ ->
        ""
    end
  end

  defp action_html(_label, _url), do: ""

  defp escape(value) do
    value
    |> String.replace("&", "&amp;")
    |> String.replace("<", "&lt;")
    |> String.replace(">", "&gt;")
    |> String.replace("\"", "&quot;")
    |> String.replace("'", "&#39;")
  end
end
