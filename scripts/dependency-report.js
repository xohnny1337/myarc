#!/usr/bin/env node
// Prints a Markdown dependency report. Used by the weekly workflow, and
// runnable by hand: node scripts/dependency-report.js
//
// It answers the questions that decide whether to act: what's behind, what
// Electron shipped since the pinned version, and whether the pinned Electron
// is on a release line that still gets security fixes.
const { execFileSync } = require('node:child_process')
const path = require('node:path')

const ROOT = path.join(__dirname, '..')
const lock = require(path.join(ROOT, 'package-lock.json'))
const pkg = require(path.join(ROOT, 'package.json'))

const npmView = (args) => {
  try {
    return JSON.parse(execFileSync('npm', ['view', ...args, '--json'], { encoding: 'utf8' }))
  } catch {
    return null
  }
}

const pinned = (name) => lock.packages[`node_modules/${name}`]?.version ?? 'unknown'
const direct = [...Object.keys(pkg.dependencies ?? {}), ...Object.keys(pkg.devDependencies ?? {})].sort()

const lines = ['## Dependency report', '', `Generated ${new Date().toISOString().slice(0, 10)}.`, '']

// --- what's behind -----------------------------------------------------------
lines.push('| Package | Pinned | Latest | Behind |', '| --- | --- | --- | --- |')
const behind = []
for (const name of direct) {
  const have = pinned(name)
  const latest = npmView([name, 'version']) ?? 'unknown'
  const isBehind = have !== latest && latest !== 'unknown'
  if (isBehind) behind.push(name)
  lines.push(`| \`${name}\` | ${have} | ${latest} | ${isBehind ? '**yes**' : 'no'} |`)
}
lines.push('')

// --- Electron: the release line that matters ---------------------------------
// Electron supports only the newest minor in each series, so a pinned
// 45.3.x gets nothing once 45.5.0 is out.
const electron = pinned('electron')
const [major, minor] = electron.split('.').map(Number)
const allVersions = npmView(['electron', 'versions']) ?? []
const times = npmView(['electron', 'time']) ?? {}
const sameMajor = allVersions.filter((v) => new RegExp(`^${major}\\.\\d+\\.\\d+$`).test(v))
const newest = sameMajor.at(-1)
const since = sameMajor.slice(sameMajor.indexOf(electron) + 1)

lines.push(`### Electron ${electron}`, '')
if (newest && newest !== electron) {
  const newestMinor = Number(newest.split('.')[1])
  if (newestMinor > minor) {
    lines.push(
      `> **On an unsupported line.** Electron patches only the newest minor in a series, so \`${major}.${minor}.x\`` +
        ` receives no further security fixes now that \`${newest}\` exists. Move to \`${newest}\`.`,
      '',
    )
  }
  lines.push(`${since.length} release(s) since the pinned version:`, '')
  for (const v of since.slice(-12)) {
    const date = (times[v] ?? '').slice(0, 10)
    lines.push(`- [\`${v}\`](https://github.com/electron/electron/releases/tag/v${v})${date ? ` — ${date}` : ''}`)
  }
} else {
  lines.push('Up to date on this major.')
}
lines.push('')

// Majors move every 8 weeks and only the latest three are supported.
const majors = [...new Set(allVersions.filter((v) => /^\d+\.\d+\.\d+$/.test(v)).map((v) => Number(v.split('.')[0])))].sort(
  (a, b) => a - b,
)
const supported = majors.slice(-3)
lines.push(
  supported.includes(major)
    ? `Electron ${major} is one of the three supported majors (${supported.join(', ')}).`
    : `> **Electron ${major} is out of support.** Supported majors: ${supported.join(', ')}. Plan an upgrade.`,
  '',
)

// --- audit -------------------------------------------------------------------
lines.push('### Audit', '')
try {
  execFileSync('npm', ['audit', '--omit=dev', '--audit-level=moderate'], { stdio: 'pipe' })
  lines.push('No known vulnerabilities in what ships inside the app.')
} catch (error) {
  const out = `${error.stdout ?? ''}`.trim()
  lines.push('```', out.slice(0, 2000) || 'npm audit reported findings.', '```')
}
lines.push('')

lines.push(
  '---',
  '',
  behind.length
    ? `Dependabot should have pull requests open for: ${behind.map((n) => `\`${n}\``).join(', ')}. ` +
        'Patch and minor merge themselves once CI is green; majors wait for review.'
    : 'Everything is current.',
)

console.log(lines.join('\n'))
