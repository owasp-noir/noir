// Run against a locally served Hwaro build, including its base path.
const assert = require("node:assert/strict");
const { chromium } = require("playwright");
const { projects, formats, version } = require("../../data/playground.json");

const base = (process.argv[2] || "http://127.0.0.1:3100").replace(/\/$/, "");

async function check(browser, lang, width, colorScheme) {
  const page = await browser.newPage({ viewport: { width, height: 844 }, colorScheme });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  page.setDefaultTimeout(5000);
  await page.goto(base + lang + "/get_started/overview/");
  const link = page.locator('.header-nav a[href$="/playground/"]');
  assert.equal(await link.getAttribute("href"), base + lang + "/playground/");
  assert.equal(await page.locator('.header-nav a[href$="/resources/"]').count(), 0);
  assert.equal(await page.locator('#sidebar a[href$="/resources/"]').count(), 1);
  if (width <= 900) {
    await page.locator("#drawerToggle").click();
    await page.locator('#sidebar a[href$="/playground/"]').click();
  } else {
    assert.equal(await page.evaluate(() => document.body.scrollWidth), width);
    await link.click();
  }
  await page.waitForURL(base + lang + "/playground/");
  assert.equal(await link.getAttribute("aria-current"), "page");
  const source = page.locator(".playground-source:visible pre code");
  const result = page.locator("[data-format]:visible pre code");
  const select = value => page.locator(`input[value="${value}"] + span`).click();

  assert.equal(await source.textContent(), projects[0].source);
  assert.equal(await result.textContent(), projects[0].outputs.plain.text);
  assert.ok((await page.locator("main footer").textContent()).includes(version));

  for (const project of projects) {
    await select(project.id);
    const counts = await page.locator(".playground-counts:visible b").allTextContents();
    assert.deepEqual(counts.map(Number), [project.endpoints, project.params]);
    for (const format of formats) {
      await select(format.id);
      const output = project.outputs[format.id];
      assert.equal(await source.textContent(), project.source);
      assert.equal(await result.textContent(), output.text);
      assert.equal(await page.locator("[data-format]:visible .code-block-head code").textContent(), output.command);
      assert.equal(await page.evaluate(() => document.body.scrollWidth), width);
    }
  }

  const url = new URL(page.url());
  assert.equal(url.searchParams.get("project"), projects.at(-1).id);
  assert.equal(url.searchParams.get("format"), formats.at(-1).id);
  const last = await result.textContent();
  await page.reload();
  assert.equal(await result.textContent(), last);
  await page.locator(".lang-switcher a:not([aria-current])").click();
  assert.equal(await result.textContent(), last);
  assert.deepEqual(errors, []);
  await page.close();
}

async function checkOutputExample(browser, lang, width, colorScheme, javaScriptEnabled) {
  const page = await browser.newPage({ viewport: { width, height: 844 }, colorScheme, javaScriptEnabled });
  const errors = [];
  page.on("pageerror", error => errors.push(error.message));
  await page.goto(base + lang + "/usage/output_formats/");
  const example = page.locator(".output-example");
  const options = example.getByRole("radio");
  assert.equal(await options.count(), formats.length);
  await options.first().focus();
  for (const [index, format] of formats.entries()) {
    if (index) await page.keyboard.press("ArrowRight");
    assert.equal(await example.locator("input:checked").inputValue(), format.id);
    const output = projects[0].outputs[format.id];
    const sample = example.locator(".output-sample:visible");
    assert.deepEqual(await sample.locator("pre code").allTextContents(), [output.command, output.text]);
    if (javaScriptEnabled) assert.equal(await sample.getByRole("button").count(), 2);
    assert.equal(await page.evaluate(() => document.body.scrollWidth), width);
  }
  assert.deepEqual(errors, []);
  await page.close();
}

(async () => {
  const browser = await chromium.launch({ executablePath: process.env.CHROMIUM });
  try {
    for (const [lang, width, theme] of [["", 1280, "dark"], ["/ko", 390, "light"]]) {
      await check(browser, lang, width, theme);
      await checkOutputExample(browser, lang, width, theme, true);
      await checkOutputExample(browser, lang, width, theme, false);
    }
    console.log(`Playground OK: ${projects.length} projects × ${formats.length} formats in EN and KO`);
  } finally {
    await browser.close();
  }
})();
