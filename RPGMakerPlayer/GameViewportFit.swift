import Foundation

/// Build 46 — the bottom black strip.
///
/// Jose's build 44 test (the MZ game, log
/// iOSRPGM-debug-839fbbf9.log, session 2026-12-08T20:58-20:59Z,
/// photo 2F77B165-...jpg, 1320x607): the game fills the height in
/// the LOG — canvas [129,0 722x451], realScale 0.601, style
/// 721.6px x 451px, inner=980x451 — but the PHOTO shows a thin
/// black strip at the bottom: the bright band ends at y=579 of
/// 607, rows 580+ truly black. Width matches the log exactly
/// (band x 174..1145 = canvas 129..851 CSS px); only the bottom
/// is short, by 27-28 photo px ≈ 20-21 CSS px.
///
/// What the strip is NOT (all proven, not guessed):
/// - Not a mid-rotation shot: the canvas rect is stable from
///   20:58:29 through 20:58:54, no resize lines after.
/// - Not map void: the start map is Map057 102Eve (17x13) whose
///   intro event transfers to Map012 BASE001 (29x22 tiles,
///   1392x1056 px — bigger than the 1200x750 stage in both
///   dimensions, so no void anywhere). Map135 102Eve002 (22x18)
///   would show a 240-game-px void on the RIGHT at origin.x=96;
///   the photo shows content across the full width, so it is
///   Map012, not Map135. The 25x15 maps (1200x720) exist but are
///   not the intro targets, and their 30-game-px bottom void
///   would predict 24.3 photo px, not the measured 27.5.
/// - Not the engine's 0.9 height reserve: build 44 removed it
///   and the log proves the canvas is 722x451, full height.
/// - Not a Pixi resolution artifact: the bundled pixi.js
///   defaults to RESOLUTION 1 (the devicePixelRatio hit is a
///   doc comment), so the backing store is 1200x750 and the
///   photo shows the full stage, correctly scaled.
///
/// What the strip IS (leading hypothesis, to be proven by the
/// probe below): the iPhone landscape bottom safe-area inset.
/// 27.5 photo px = 59.8 device px = 19.9 pt, against the 21 pt
/// home-indicator inset (21 pt = 63 device px = 29.0 photo px;
/// within the ±1-2 px measurement error of a downscaled
/// screenshot). The game's index.html ships
/// `<meta name="viewport" content="user-scalable=no">` with NO
/// `viewport-fit=cover`. Without that value iOS keeps the page's
/// composited layers inside the safe area, so the WebGL canvas
/// — whose DOM layout is provably full-height — is clipped at
/// the bottom by the home-indicator inset while the other three
/// edges (which have no safe-area inset in landscape) render
/// full-bleed. That is exactly the observed pattern: layout
/// full-height, painted content ~21 CSS px short, bottom only.
/// RPGPlayer is native (no web view, no viewport meta), which is
/// why its photo is full-height.
///
/// The fix (this file + the server hook in LocalGameServer):
/// the local server adds `viewport-fit=cover` to the viewport
/// meta's content attribute when it serves an HTML file, so the
/// page opts into extending under the safe area. Game files on
/// disk are never touched; the rewrite happens on the served
/// bytes only. It never invents a viewport meta — a document
/// with no viewport meta is served unchanged, because adding
/// one (with a width= value) would change the 980 px layout
/// viewport the engine's fit math depends on.
///
/// The probe (GameViewportFit.probeScript, injected in
/// PlayerView): logs one `viewport:` line per geometry settle
/// with the layout viewport, the visual viewport (height /
/// scale / offsets — the visual viewport is what the safe area
/// actually insets), the canvas rect + style + backing store,
/// and the four env(safe-area-inset-*) values measured through
/// a probe element. The native half (webView frame +
/// safeAreaInsets, in PlayerView.refitCanvasAfterRotation) logs
/// the same settle from the UIKit side. The next device log
/// proves whether the strip is gone and, if not, which of the
/// two viewports is short.
enum ViewportMetaRewrite {

    /// Matches a `<meta ...>` tag (any attributes, any case).
    /// The harness extracts this pattern and runs it in Node,
    /// so keep it a plain string literal.
    static let metaTagPattern = "<meta\\b[^>]*>"

    /// Matches name="viewport" (double/single/unquoted, any
    /// case) inside a tag.
    static let viewportNamePattern = "\\bname\\s*=\\s*[\"']?viewport[\"']?"

    /// Matches content="..." (quoted — value in group 2, quote
    /// in group 1) or content=... (unquoted — value in group 3).
    static let contentAttrPattern = "\\bcontent\\s*=\\s*(?:([\"'])(.*?)\\1|([^\\s\"'>]+))"

    /// The value appended to a viewport meta's content when it
    /// lacks one. `viewport-fit=cover` opts the page into
    /// extending under the safe area (the home-indicator inset
    /// in landscape); without it iOS keeps the page's composited
    /// layers inside the safe area.
    static let coverValue = "viewport-fit=cover"

    enum Outcome: String {
        /// `viewport-fit=cover` appended to the content value.
        case injected
        /// The viewport meta had no content attribute; one was
        /// added with just the cover value.
        case addedContent
        /// The content already has a viewport-fit value (cover
        /// or contain) — the game's own choice is left alone.
        case alreadyPresent
        /// No viewport meta in the document — the HTML is
        /// returned unchanged; a viewport meta is never invented.
        case noViewportMeta
    }

    /// Returns the HTML with `viewport-fit=cover` added to the
    /// first viewport meta's content, and what happened. Pure —
    /// no file access — so the harness can test it directly
    /// against the real index.html. Attribute order, quote
    /// style, and case are all handled: the tag is found first,
    /// then the name and content attributes are searched
    /// independently inside it, so content-before-name and
    /// uppercase tags both work.
    static func rewrite(html: String) -> (html: String, outcome: Outcome) {
        guard let tagRegex = try? NSRegularExpression(pattern: metaTagPattern, options: [.caseInsensitive]),
              let nameRegex = try? NSRegularExpression(pattern: viewportNamePattern, options: [.caseInsensitive]),
              let contentRegex = try? NSRegularExpression(pattern: contentAttrPattern, options: [.caseInsensitive])
        else { return (html, .noViewportMeta) }

        let fullRange = NSRange(html.startIndex..., in: html)
        // The first <meta> tag whose name is viewport. The name
        // search is restricted to the tag's own range, so a
        // "viewport" string elsewhere in the document cannot
        // false-positive.
        guard let tagMatch = tagRegex.matches(in: html, range: fullRange).first(where: { match in
            nameRegex.firstMatch(in: html, range: match.range) != nil
        }) else { return (html, .noViewportMeta) }

        let tagRange = tagMatch.range
        if let contentMatch = contentRegex.firstMatch(in: html, range: tagRange) {
            // Quoted value is group 2, unquoted is group 3; the
            // other group's location is NSNotFound.
            let valueRange: NSRange
            if contentMatch.range(at: 2).location != NSNotFound {
                valueRange = contentMatch.range(at: 2)
            } else {
                valueRange = contentMatch.range(at: 3)
            }
            guard let valueSwiftRange = Range(valueRange, in: html) else { return (html, .noViewportMeta) }
            let value = String(html[valueSwiftRange])
            if value.lowercased().contains("viewport-fit") {
                return (html, .alreadyPresent)
            }
            let newValue = value.isEmpty ? coverValue : value + ", " + coverValue
            var result = html
            result.replaceSubrange(valueSwiftRange, with: newValue)
            return (result, .injected)
        }
        // Viewport meta with no content attribute: add one with
        // just the cover value, inserted before the closing ">".
        guard let tagSwiftRange = Range(tagRange, in: html) else { return (html, .noViewportMeta) }
        let tag = String(html[tagSwiftRange])
        guard tag.hasSuffix(">") else { return (html, .noViewportMeta) }
        var result = html
        result.replaceSubrange(tagSwiftRange, with: String(tag.dropLast()) + " content=\"\(coverValue)\">")
        return (result, .addedContent)
    }
}

/// The viewport/safe-area probe. Injected at document start in
/// PlayerView, after the build 44 fit scripts. Posts kind
/// `viewport` through the existing rpgConsole handler, so it
/// lands in the debug log as `js viewport: viewport: ...`.
/// Everything is guarded: the script never throws, and it stays
/// silent on the preload page (no canvas and no Graphics), so it
/// adds no noise to the log. One line per geometry settle
/// (deduplicated), plus two early logs for slow boots.
enum GameViewportFit {

    static let probeScript = """
    (function () {
      if (window.__iosrpgmViewportProbe) return;
      window.__iosrpgmViewportProbe = true;
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'viewport', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      // env(safe-area-inset-*) is only readable through CSS, so
      // measure it with a fixed probe element whose paddings are
      // the four insets. Returns e.g. {t:'0px', b:'21px', ...}
      // or null when the APIs are absent (non-iOS, old WebKit).
      // The element is 0x0, fixed, hidden, and removed at once —
      // it cannot affect layout.
      function safeInsets() {
        try {
          if (!document.documentElement || !document.createElement) return null;
          var el = document.createElement('div');
          el.style.cssText = 'position:fixed;top:0;left:0;width:0;height:0;visibility:hidden;pointer-events:none;' +
            'padding-top:env(safe-area-inset-top);padding-bottom:env(safe-area-inset-bottom);' +
            'padding-left:env(safe-area-inset-left);padding-right:env(safe-area-inset-right);';
          document.documentElement.appendChild(el);
          var cs = getComputedStyle(el);
          var r = { t: cs.paddingTop, b: cs.paddingBottom, l: cs.paddingLeft, r: cs.paddingRight };
          el.remove();
          return r;
        } catch (e) { return null; }
      }
      function log() {
        try {
          var c = null;
          try { c = document.querySelector ? document.querySelector('canvas') : null; } catch (e) {}
          // No canvas and no engine (e.g. the preload page):
          // nothing to measure, stay silent.
          if (!c && typeof window.Graphics === 'undefined') return;
          var vv = null;
          try { vv = window.visualViewport || null; } catch (e) {}
          var de = document.documentElement;
          var si = safeInsets();
          var line = 'viewport: inner=' + window.innerWidth + 'x' + window.innerHeight +
            ' vv=' + (vv ? (vv.width + 'x' + vv.height + ' scale=' + vv.scale + ' offTop=' + vv.offsetTop + ' offLeft=' + vv.offsetLeft) : 'n/a') +
            ' docEl=' + (de ? (de.clientWidth + 'x' + de.clientHeight) : 'n/a') +
            ' bodyScroll=' + (document.body ? (document.body.scrollWidth + 'x' + document.body.scrollHeight) : 'n/a') +
            ' scroll=' + window.scrollX + ',' + window.scrollY +
            ' canvas=' + (c ? ('rect=[' + Math.round(c.getBoundingClientRect().left) + ',' + Math.round(c.getBoundingClientRect().top) + ' ' +
              Math.round(c.getBoundingClientRect().width) + 'x' + Math.round(c.getBoundingClientRect().height) + ']' +
              ' style=' + ((c.style && c.style.width) || '?') + 'x' + ((c.style && c.style.height) || '?') +
              ' attr=' + c.width + 'x' + c.height) : 'none') +
            ' safe=' + (si ? ('t=' + si.t + ' b=' + si.b + ' l=' + si.l + ' r=' + si.r) : 'n/a');
          // Dedupe on the line itself: a resize storm (rotation
          // + engine re-fit) must not spam the log.
          if (line === log.last) return;
          log.last = line;
          send(line);
        } catch (e) {}
      }
      var t = null;
      function schedule() { if (t) clearTimeout(t); t = setTimeout(log, 250); }
      window.addEventListener('resize', schedule);
      window.addEventListener('orientationchange', schedule);
      // The initial state even if no resize ever fires (a game
      // launched straight into landscape), and a second one for
      // slow boots — the canvas may not exist at 2s.
      setTimeout(log, 2000);
      setTimeout(log, 5000);
    })();
    """

    /// Build 49 — bottom-strip diagnostic bar (Issue 2). A 4 px
    /// red bar, fixed to the very bottom of the page
    /// (`position:fixed; bottom:0`), pointer-events none,
    /// z-index max, so it cannot intercept input or move game
    /// content. If the next photo shows the red bar at the
    /// bottom, the PAGE reaches the bottom and the strip is the
    /// game canvas (or something above it) not reaching it. If
    /// the red bar is MISSING while the strip is black, WebKit
    /// is clipping the page itself. Diagnostic only — remove
    /// with the magenta/cyan in the next build.
    static let stripBarScript = """
    (function () {
      if (window.__iosrpgmStripBar) return;
      window.__iosrpgmStripBar = true;
      function send(msg) {
        try {
          window.webkit.messageHandlers.rpgConsole.postMessage({
            kind: 'viewport', message: String(msg), source: '', line: 0
          });
        } catch (e) {}
      }
      function addBar() {
        try {
          if (document.querySelector && document.querySelector('#__iosrpgmStripBar')) return true;
          var el = document.createElement('div');
          el.id = '__iosrpgmStripBar';
          el.style.cssText = 'position:fixed;left:0;right:0;bottom:0;height:4px;background:#ff0000;z-index:2147483647;pointer-events:none;';
          (document.body || document.documentElement).appendChild(el);
          send('strip bar installed (4px red, fixed bottom:0)');
          return true;
        } catch (e) { return false; }
      }
      if (!addBar()) {
        var t = setInterval(function () { if (addBar()) clearInterval(t); }, 500);
        setTimeout(function () { clearInterval(t); }, 10000);
      }
    })();
    """
}
