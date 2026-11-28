import { createApp } from "./app.js";

// Fail loudly at startup rather than on the first request that needs the key.
if (!process.env.ANTHROPIC_API_KEY) {
  throw new Error("ANTHROPIC_API_KEY is not set — refusing to start");
}

const PORT = Number(process.env.PORT) || 3001;
// Loopback by default: nginx in front of it is the public entry point (TLS,
// auth_request for the static site); the backend has no business being reachable
// directly from outside.
const HOST = process.env.HOST || "127.0.0.1";

createApp().listen(PORT, HOST, () => {
  console.log(`calorie-tracker-server listening on ${HOST}:${PORT}`);
});
