/**
Copyright(c) <2019> <https://github.com/cyrus13>

Permission is hereby granted, free of charge, to any person obtaining a copy
of this software and associated documentation files (the "Software"), to deal
in the Software without restriction, including without limitation the rights
to use, copy, modify, merge, publish, distribute, sublicense, and/or sell
copies of the Software, and to permit persons to whom the Software is
furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND,
EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF
MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT.
IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM,
DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR
OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE
OR OTHER DEALINGS IN THE SOFTWARE.

------------------------------------------------------------------------------
Adapted for LLM / agent calls from MQL5 (incl. Strategy Tester / backtest):
  - Post now sends application/json by default.
  - PostJson/GetEx add custom headers (x-api-key, Authorization, anthropic-version, ...)
    and a per-call timeout (LLM agents can be slow).
  - All calls are synchronous (blocking) and never throw across the native
    boundary: failures are returned as a string prefixed with "ERROR:" so a
    network/timeout problem cannot crash the Strategy Tester.
**/

using System;
using System.Net;
using System.Net.Http;
using System.Net.Http.Headers;
using System.Runtime.InteropServices;
using System.Text;
using System.Threading;

namespace Cyrus.Mql5
{
    public class RestMQL
    {
        // One shared HttpClient (avoids socket exhaustion). The instance Timeout
        // is left high; per-call timeouts are enforced with a CancellationToken.
        private static readonly HttpClient httpClient = CreateClient();

        private static HttpClient CreateClient()
        {
            // Modern LLM APIs require TLS 1.2+. Older .NET Framework defaults can
            // negotiate SSL3/TLS1.0, which gets rejected.
            try { ServicePointManager.SecurityProtocol |= SecurityProtocolType.Tls12; } catch { }
            // Disable "Expect: 100-continue": on .NET Framework it makes POSTs hang
            // waiting for a 100 response that many servers never send.
            ServicePointManager.Expect100Continue = false;
            var c = new HttpClient();
            c.Timeout = Timeout.InfiniteTimeSpan; // real timeout comes from the per-call token
            return c;
        }

        // -------- Backward-compatible API (used by testmqldll.mq5) --------

        [DllExport("Get", CallingConvention = CallingConvention.StdCall)]
        [return: MarshalAs(UnmanagedType.LPTStr)]
        public static string Get([In, MarshalAs(UnmanagedType.LPTStr)] string url)
        {
            return GetEx(url, null, 0);
        }

        // Now defaults to Content-Type: application/json (LLM endpoints expect it).
        [DllExport("Post", CallingConvention = CallingConvention.StdCall)]
        [return: MarshalAs(UnmanagedType.LPTStr)]
        public static string Post(
            [In, MarshalAs(UnmanagedType.LPTStr)] string url,
            [In, MarshalAs(UnmanagedType.LPTStr)] string data)
        {
            return PostJson(url, data, null, 0);
        }

        // -------- Extended API for LLM / agent calls --------

        /// <summary>
        /// POST a JSON body with optional custom headers and a per-call timeout.
        /// </summary>
        /// <param name="url">Endpoint URL.</param>
        /// <param name="jsonBody">Raw JSON payload.</param>
        /// <param name="headers">Headers as "Name: Value" lines separated by \n (may be empty/null).</param>
        /// <param name="timeoutSeconds">Per-call timeout; 0 or less means no timeout (wait indefinitely).</param>
        [DllExport("PostJson", CallingConvention = CallingConvention.StdCall)]
        [return: MarshalAs(UnmanagedType.LPTStr)]
        public static string PostJson(
            [In, MarshalAs(UnmanagedType.LPTStr)] string url,
            [In, MarshalAs(UnmanagedType.LPTStr)] string jsonBody,
            [In, MarshalAs(UnmanagedType.LPTStr)] string headers,
            int timeoutSeconds)
        {
            try
            {
                using (var req = new HttpRequestMessage(HttpMethod.Post, new Uri(url)))
                {
                    req.Content = new StringContent(jsonBody ?? string.Empty, Encoding.UTF8, "application/json");
                    AddHeaders(req, headers);
                    return Send(req, timeoutSeconds);
                }
            }
            catch (Exception ex) { return "ERROR: " + Flatten(ex); }
        }

        /// <summary>GET with optional custom headers and a per-call timeout.</summary>
        [DllExport("GetEx", CallingConvention = CallingConvention.StdCall)]
        [return: MarshalAs(UnmanagedType.LPTStr)]
        public static string GetEx(
            [In, MarshalAs(UnmanagedType.LPTStr)] string url,
            [In, MarshalAs(UnmanagedType.LPTStr)] string headers,
            int timeoutSeconds)
        {
            try
            {
                using (var req = new HttpRequestMessage(HttpMethod.Get, new Uri(url)))
                {
                    AddHeaders(req, headers);
                    return Send(req, timeoutSeconds);
                }
            }
            catch (Exception ex) { return "ERROR: " + Flatten(ex); }
        }

        // -------- Helpers --------

        private static string Send(HttpRequestMessage req, int timeoutSeconds)
        {
            CancellationTokenSource cts = null;
            try
            {
                req.Headers.ExpectContinue = false;

                var token = CancellationToken.None;
                if (timeoutSeconds > 0)
                {
                    cts = new CancellationTokenSource(TimeSpan.FromSeconds(timeoutSeconds));
                    token = cts.Token;
                }

                using (var resp = httpClient.SendAsync(req, HttpCompletionOption.ResponseContentRead, token)
                                            .GetAwaiter().GetResult())
                {
                    return resp.Content.ReadAsStringAsync().GetAwaiter().GetResult();
                }
            }
            catch (OperationCanceledException)
            {
                return "ERROR: timeout after " + timeoutSeconds + "s";
            }
            finally
            {
                if (cts != null) cts.Dispose();
            }
        }

        // Headers come from MQL as "Name: Value" lines joined by \n.
        // Content-Type is routed to the content headers (HttpClient requires that).
        private static void AddHeaders(HttpRequestMessage req, string headers)
        {
            if (string.IsNullOrEmpty(headers)) return;

            var lines = headers.Split(new[] { '\r', '\n' }, StringSplitOptions.RemoveEmptyEntries);
            foreach (var line in lines)
            {
                int sep = line.IndexOf(':');
                if (sep <= 0) continue;

                var name = line.Substring(0, sep).Trim();
                var value = line.Substring(sep + 1).Trim();
                if (name.Length == 0) continue;

                if (name.Equals("Content-Type", StringComparison.OrdinalIgnoreCase))
                {
                    if (req.Content != null)
                    {
                        try { req.Content.Headers.ContentType = MediaTypeHeaderValue.Parse(value); } catch { }
                    }
                    continue;
                }

                // TryAddWithoutValidation accepts API headers like x-api-key / anthropic-version.
                if (!req.Headers.TryAddWithoutValidation(name, value) && req.Content != null)
                {
                    req.Content.Headers.TryAddWithoutValidation(name, value);
                }
            }
        }

        private static string Flatten(Exception ex)
        {
            var sb = new StringBuilder();
            while (ex != null)
            {
                sb.Append(ex.Message);
                ex = ex.InnerException;
                if (ex != null) sb.Append(" | ");
            }
            return sb.ToString();
        }
    }
}
