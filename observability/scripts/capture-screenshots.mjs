// Takes the dashboard screenshots with a headless Chromium (Playwright).
// Run it through capture-screenshots.sh (which runs this inside the pinned
// Playwright image); credentials come from the environment only:
//   GRAFANA_URL            default http://127.0.0.1:3000
//   GRAFANA_ADMIN_USER     default admin
//   GRAFANA_ADMIN_PASSWORD required
//   OUT_DIR                default /out
//   RANGE                  Grafana time range, default "now-25m" (to "now")
//   SHOTS                  comma list to capture a subset, e.g. "alerts-firing"
import { chromium } from "playwright";

const base = process.env.GRAFANA_URL ?? "http://127.0.0.1:3000";
const user = process.env.GRAFANA_ADMIN_USER ?? "admin";
const pass = process.env.GRAFANA_ADMIN_PASSWORD;
const out = process.env.OUT_DIR ?? "/out";
const range = process.env.RANGE ?? "now-25m";
const only = process.env.SHOTS ? process.env.SHOTS.split(",") : null;
if (!pass) {
  console.error("GRAFANA_ADMIN_PASSWORD is required");
  process.exit(2);
}

// kiosk = no menu/sidebar, so no user name or navigation ends up in the image.
const dash = (uid, extra = "") =>
  `${base}/d/${uid}?orgId=1&from=${range}&to=now&kiosk&theme=dark${extra}`;

// Viewport width is 1600; heights differ because dashboards differ in length.
const shots = [
  { name: "application", url: dash("app-overview", "&var-level=All"), height: 1250 },
  { name: "host", url: dash("host-overview"), height: 1180 },
  { name: "containers", url: dash("containers-overview"), height: 1450 },
  // Only error logs next to the 5xx ratio: the "investigate an error spike" view.
  { name: "application-logs-correlation", url: dash("app-overview", "&var-level=error"), height: 1250 },
  // Grafana Alerting list of the Prometheus (data source-managed) rules.
  { name: "alerts-firing", url: `${base}/alerting/list?view=list&search=state:firing`, height: 1000, delay: 12000 },
];

const browser = await chromium.launch();
// Basic auth header = programmatic login with the env credentials.
const context = await browser.newContext({
  viewport: { width: 1600, height: 1000 },
  httpCredentials: { username: user, password: pass },
  extraHTTPHeaders: { Authorization: "Basic " + Buffer.from(`${user}:${pass}`).toString("base64") },
});

for (const s of shots) {
  if (only && !only.includes(s.name)) continue;
  const page = await context.newPage();
  await page.setViewportSize({ width: 1600, height: s.height });
  await page.goto(s.url, { waitUntil: "networkidle" });
  await page.waitForTimeout(s.delay ?? 9000); // let panels finish querying
  await page.screenshot({ path: `${out}/${s.name}.png` });
  console.log("saved", `${s.name}.png`);
  await page.close();
}
await browser.close();
