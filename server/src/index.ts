import { createApp } from "./app.js";

// Fail loudly at startup rather than on the first request that needs the key.
if (!process.env.ANTHROPIC_API_KEY) {
  throw new Error("ANTHROPIC_API_KEY is not set — refusing to start");
}

const PORT = Number(process.env.PORT) || 3001;
// Loopback by default: the API routes rely on nginx's auth_request for access
// control, so the backend must never be reachable directly from outside.
const HOST = process.env.HOST || "127.0.0.1";

createApp().listen(PORT, HOST, () => {
  console.log(`calorie-tracker-server listening on ${HOST}:${PORT}`);
});
