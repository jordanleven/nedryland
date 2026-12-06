// Finicky routes every clicked link to a browser.
// Local dev servers (any localhost or 127.0.0.1 port) open in Chrome;
// everything else opens in Safari.
export default {
  defaultBrowser: "Safari",
  handlers: [
    {
      match: /^https?:\/\/(localhost|127\.0\.0\.1)(:\d+)?(\/|$)/,
      browser: "Google Chrome",
    },
  ],
};
