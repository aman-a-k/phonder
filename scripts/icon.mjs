// Draws art/icon.svg as art/icon.png. Needs Playwright with Chromium.
import { readFileSync } from "node:fs";
import { createRequire } from "node:module";
const { chromium } = createRequire(import.meta.url)(process.env.PLAYWRIGHT ?? "playwright");
const browser = await chromium.launch();
const page = await browser.newPage({ viewport: { width: 1024, height: 1024 } });
await page.setContent(`<style>*{margin:0}svg{display:block}</style>${readFileSync("art/icon.svg", "utf8")}`);
await page.screenshot({ path: "art/icon.png", omitBackground: true });
await browser.close();
