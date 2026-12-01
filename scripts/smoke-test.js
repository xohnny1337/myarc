// Boots the real app code and checks the things a broken dependency bump
// would break: window, tabs, page loading, the command bar, find in page,
// spaces, and ad blocking. Run with: npm test
//
// It runs the app's own modules rather than the packaged binary, so a
// failure points at a specific feature instead of "it didn't start".
const path = require('node:path')
const fs = require('node:fs')
const os = require('node:os')
const { app, session } = require('electron')

const ROOT = path.join(__dirname, '..')
const { Store } = require(path.join(ROOT, 'lib/store'))
const { Browser, registerIpc } = require(path.join(ROOT, 'lib/browser'))
const { Histories } = require(path.join(ROOT, 'lib/history'))
const { loadBlocker } = require(path.join(ROOT, 'lib/adblock'))
const { buildMenu } = require(path.join(ROOT, 'lib/menu'))

const OFFLINE = process.argv.includes('--offline') // skip checks that need the network
const TIMEOUT = 120_000
const wait = (ms) => new Promise((resolve) => setTimeout(resolve, ms))

const results = []
function check(name, pass, detail = '') {
  results.push({ name, pass })
  console.log(`${pass ? 'ok  ' : 'FAIL'}  ${name}${detail && !pass ? ` — ${detail}` : ''}`)
}

// A local page, so the core checks don't depend on the network.
function localPage(dir, name, body) {
  const file = path.join(dir, `${name}.html`)
  fs.writeFileSync(file, `<!doctype html><title>${name}</title><body>${body}</body>`)
  return `file://${file}`
}

async function main() {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'myarc-smoke-'))
  app.setPath('userData', dir)
  await app.whenReady()

  const store = new Store(path.join(dir, 'bookmarks.json'))
  const histories = new Histories(dir)
  const browser = new Browser(store, histories)
  registerIpc(() => browser)

  // The sidebar and command bar are real pages; a syntax error there would
  // show up here as a console error.
  const consoleErrors = []
  for (const wc of [browser.win.webContents, browser.palette.webContents]) {
    wc.on('console-message', (e) => {
      if (e.level === 'error') consoleErrors.push(e.message)
    })
  }

  await new Promise((resolve) => browser.win.webContents.once('did-finish-load', resolve))
  check('sidebar loads', true)

  check('app menu builds', !!buildMenu(() => browser, store.space.favorites))

  // --- tabs -----------------------------------------------------------------
  const hello = localPage(dir, 'hello', '<h1 id=h>Hello smoke hello</h1>')
  const tab = browser.createTab(hello)
  await wait(1500)
  const title = await tab.view.webContents.executeJavaScript('document.title')
  check('tab loads a page', title === 'hello', `title was ${title}`)

  const bounds = tab.view.getBounds()
  check('page is laid out beside the sidebar', bounds.width > 100 && bounds.x >= browser.sidebarWidth - 1, JSON.stringify(bounds))

  // --- command bar ----------------------------------------------------------
  await browser.showPalette(true)
  await wait(400)
  // Not webContents.isFocused(): that follows OS window focus, which is
  // whatever happens to be in front of the test. The input being focused
  // inside the page is the signal that matters.
  const palette = {
    open: browser.paletteOpen,
    visible: browser.palette.getVisible(),
    input: await browser.palette.webContents.executeJavaScript('document.activeElement && document.activeElement.id'),
  }
  browser.hidePalette()
  check(
    'command bar opens with the input focused',
    palette.open && palette.visible && palette.input === 'q' && browser.paletteOpen === false,
    JSON.stringify(palette),
  )

  // --- find in page ---------------------------------------------------------
  await browser.openFind()
  await wait(400)
  const found = await new Promise((resolve) => {
    tab.view.webContents.once('found-in-page', (_e, r) => resolve(r))
    browser.find('hello', true, false)
    setTimeout(() => resolve(null), 5000)
  })
  browser.closeFind()
  check('find in page reports matches', found?.matches === 2, `matches=${found?.matches}`)

  // --- spaces ---------------------------------------------------------------
  const first = store.space.id
  browser.newSpace()
  await wait(300)
  const second = store.space.id
  const isolated = second !== first && store.space.favorites.length === 0
  browser.switchSpace(first)
  await wait(300)
  check('spaces switch and start empty', isolated && store.space.id === first)

  // --- incognito ------------------------------------------------------------
  browser.openIncognito()
  browser.hidePalette()
  await wait(300)
  const incognito = browser.inIncognito() && !!store.temporary
  browser.switchSpace(first)
  await wait(300)
  check('incognito opens and is discarded on leave', incognito && store.temporary === null)

  // --- session --------------------------------------------------------------
  browser.saveSession()
  check('session is saved', fs.existsSync(path.join(dir, 'session.json')))

  // --- permissions ----------------------------------------------------------
  const denied = await browser.permissions.request(store.space.id, browser.win.webContents, 'geolocation', {
    requestingUrl: 'https://example.com/',
  })
  check('permissions deny requests from the browser UI', denied === false)

  // --- ad blocker (needs the network for its lists) -------------------------
  if (OFFLINE) {
    console.log('skip  ad blocker (offline)')
  } else {
    const blocker = await loadBlocker(dir)
    browser.setBlocker(blocker)
    await wait(500)
    const blocked = await tab.view.webContents.executeJavaScript(`
      new Promise((r) => {
        const s = document.createElement('script')
        s.src = 'https://securepubads.g.doubleclick.net/tag/js/gpt.js?t=' + Math.random()
        s.onload = () => r('loaded')
        s.onerror = () => r('blocked')
        document.head.append(s)
      })`)
    check('ad blocker blocks a known ad script', blocked === 'blocked', blocked)
  }

  // --- a real page ----------------------------------------------------------
  if (OFFLINE) {
    console.log('skip  https page load (offline)')
  } else {
    const web = browser.createTab('https://example.com/')
    await wait(6000)
    check('loads an https page', /example/i.test(web.title), `title was "${web.title}"`)
    // History only records http(s), so it's checked after a real page loads.
    const recorded = browser.historyFor().ranked().some((e) => e.url.includes('example.com'))
    check('history records the visit', recorded)
  }

  check('no console errors in the browser UI', consoleErrors.length === 0, consoleErrors[0])

  // Electron and Chromium versions, for the CI log.
  console.log(`\nelectron ${process.versions.electron}  chromium ${process.versions.chrome}  node ${process.versions.node}`)

  const failed = results.filter((r) => !r.pass)
  console.log(`\n${results.length - failed.length}/${results.length} checks passed`)
  await session.defaultSession.clearStorageData().catch(() => {})
  app.exit(failed.length === 0 ? 0 : 1)
}

setTimeout(() => {
  console.error(`\nsmoke test timed out after ${TIMEOUT / 1000}s`)
  app.exit(1)
}, TIMEOUT)

main().catch((error) => {
  console.error('\nsmoke test crashed:', error)
  app.exit(1)
})
