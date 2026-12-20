// SPDX-License-Identifier: Apache-2.0
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import test from 'node:test';
import { fileURLToPath } from 'node:url';
import '../Resources/i18n.js';

const native = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const ATTRIBUTION = 'by Daniel.YE  AL29-4 https://danielye2011.uk';

function read(relative) {
  return fs.readFileSync(path.join(native, relative), 'utf8');
}

function visible(html) {
  return html.replace(/<[^>]+>/g, '');
}

test('splash, footer, and dialog show the exact attribution and the AppIcon', () => {
  const html = read('Resources/index.html');
  const css = read('Resources/style.css');
  const app = read('Resources/app.js');
  const lines = [...html.matchAll(/<p class="attribution"[^>]*>[\s\S]*?<\/p>/g)].map(match => visible(match[0]));
  assert.deepEqual(lines, [ATTRIBUTION, ATTRIBUTION, ATTRIBUTION]);
  assert.equal(html.includes('M5 7h7'), false);
  assert.match(html, /<img class="splash-icon" src="AppIcon\.png"/);
  assert.match(html, /<img class="brand-mark" src="AppIcon\.png"/);
  assert.match(html, /<p class="splash-wordmark">WLSA<span class="brand-plus">Plus<\/span><\/p>/);
  const footerAt = html.indexOf('class="app-footer"');
  const viewAt = html.indexOf('id="view"');
  const mainClose = html.indexOf('</main>');
  assert.ok(viewAt < mainClose && mainClose < footerAt, 'footer stays in the window chrome, after the page view');
  assert.match(html, /<footer class="dialog-attribution"/);
  assert.match(css, /backdrop-filter:\s*blur\(28px\)/);
  assert.match(css, /font-size:\s*medium/);
  assert.match(css, /@media\(prefers-reduced-motion:reduce\)/);
  assert.match(app, /function dismissSplash\(/);
  assert.match(app, /prefers-reduced-motion: reduce/);
  assert.match(app, /a\.attribution-link/);
  assert.match(read('Sources/App/Program.swift'), /NSVisualEffectView/);
  assert.ok(visible(read('Sources/Platform/UserServices.swift')).includes(ATTRIBUTION));

  const png = fs.readFileSync(path.join(native, 'Resources/AppIcon.png'));
  const icns = fs.readFileSync(path.join(native, 'Icon/AppIcon.icns'));
  let offset = 8;
  let icon = null;
  while (offset < icns.length) {
    const type = icns.subarray(offset, offset + 4).toString('latin1');
    const length = icns.readUInt32BE(offset + 4);
    if (type === 'ic10') icon = icns.subarray(offset + 8, offset + length);
    offset += length;
  }
  assert.ok(icon);
  assert.ok(png.equals(icon), 'in-app logo is the 1024px AppIcon bitmap');
});

test('release app is signed with the pinned identity, the pkg is not, and updates stay on zip', () => {
  const build = read('scripts/build.sh');
  const release = read('scripts/release.sh');
  // Non-relocatable bundle: otherwise Installer upgrades another copy (e.g. out/WLSAPlus.app) instead of /Applications.
  assert.match(build, /\/usr\/bin\/pkgbuild --analyze --root "\$pkg_root" "\$pkg_plist"/);
  assert.match(build, /PlistBuddy -c 'Set :0:BundleIsRelocatable false' "\$pkg_plist"/);
  assert.match(build, /\/usr\/bin\/pkgbuild --root "\$pkg_root" --component-plist "\$pkg_plist" --install-location \/Applications/);
  assert.equal(build.includes('pkgbuild --component "$app"'), false);
  assert.match(build, /\/usr\/bin\/productbuild --sign "\$pkg_identity"/);
  assert.match(build, /\/usr\/bin\/productbuild --package "\$pkg_component" "\$pkg_out"/);
  assert.match(build, /out\/WLSAPlus-\$\{version\}-macOS-universal\.pkg/);
  assert.match(build, /WLSAPLUS_PKG_SIGN_IDENTITY is unset/);
  assert.equal(build.includes('productbuild --sign "-"'), false);
  assert.equal(build.includes("productbuild --sign '-'"), false);
  // The self-signed app certificate must never sign the pkg: Installer reports "untrusted" for it.
  assert.match(build, /pkg_identity="\$\{WLSAPLUS_PKG_SIGN_IDENTITY:-\}"/);
  assert.equal(/pkg_identity="\$\{WLSAPLUS_SIGN_IDENTITY/.test(build), false);
  assert.match(build, /identity="\$\{WLSAPLUS_SIGN_IDENTITY:--\}"/);
  assert.equal(release.includes('WLSAPLUS_PKG_SIGN_IDENTITY'), false);
  assert.match(release, /WLSAPLUS_SIGN_IDENTITY='764D4389AAFA0C50311E39C17DDFA1981ABEF86C'/);
  assert.match(release, /cannot be ad-hoc signed/);
  assert.match(release, /WLSAPlus-\$WLSAPLUS_VERSION-macOS-universal\.pkg/);
  assert.match(release, /--file "arm64=release-assets\/WLSAPlus-\$WLSAPLUS_VERSION-mac-arm64\.zip"/);
  assert.match(release, /--file "universal=release-assets\/WLSAPlus-\$WLSAPLUS_VERSION-macOS-universal\.zip"/);
  assert.equal(release.includes('update-manifest') && release.includes('.pkg" \\'), false);
  assert.match(build, /\/usr\/bin\/xattr -cr "\$app"/);
  assert.match(build, /\/usr\/bin\/xattr -cr "\$pkg_root\/WLSAPlus\.app"/);
  assert.match(release, /\/usr\/bin\/xattr -cr "\$stage\/WLSAPlus\.app"/);
});

test('VPN fair-use usage is forwarded to the interface', () => {
  const app = read('Resources/app.js');
  const service = read('Sources/Platform/VPNService.swift');
  const helper = read('Sources/Platform/VPNHelper.swift');
  assert.match(app, /function fairUseMeter\(/);
  assert.match(app, /Last 24 hours/);
  assert.match(app, /Last 30 days/);
  assert.match(service, /fairUseDayBytes/);
  assert.match(service, /fairUseMonthBytes/);
  assert.match(service, /vpnFairUseDisplay/);
  assert.match(helper, /ensureFairUseStore\(/);
  assert.match(helper, /systemUptime/);
  assert.match(helper, /absorb\(/);
});

test('homework views render as tables on home, progress, and the assistant', () => {
  const app = read('Resources/app.js');
  const assistant = read('Resources/assistant.js');
  assert.match(app, /function assignmentTable\(/);
  assert.match(app, /<th>Assignment<\/th><th>Course<\/th><th>Due<\/th><th>Score<\/th>/);
  assert.match(app, /assignmentTable\(nextDue,\{compact:true\}\)/);
  assert.match(app, /function assistantHomeworkTable\(/);
  assert.match(app, /chatTable\(item\.table\)/);
  assert.match(assistant, /table: \{columns: t\.assignmentColumns, rows\}/);
});
