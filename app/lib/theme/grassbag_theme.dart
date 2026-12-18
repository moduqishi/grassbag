import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/material.dart';

/// 6 OKLCH-calibrated accent presets (Default = Ocean-Slate Blue `teal`).
enum GrassBagAccent {
  teal('海湾蓝', Color(0xFF1F5F87), Color(0xFF56B0EE)),
  mist('雾蓝', Color(0xFF3E59A6), Color(0xFF94A4FB)),
  moss('苔青', Color(0xFF23635C), Color(0xFF48C78E)),
  dusk('暮紫', Color(0xFF615183), Color(0xFFB48EF2)),
  amber('琥珀', Color(0xFF7D5726), Color(0xFFF0AE46)),
  graphite('石墨', Color(0xFF2C2E32), Color(0xFFD8DCE6));

  const GrassBagAccent(this.label, this.swatch, this.swatchDark);
  final String label;
  final Color swatch;
  final Color swatchDark;

  Color swatchFor(bool isDark) => isDark ? swatchDark : swatch;
}

/// 3 performance/visual glass tiers mapped onto `liquid_glass_widgets`.
enum GrassBagGlassTier {
  liquid('液态'),
  frosted('磨砂'),
  solid('纯色');

  const GrassBagGlassTier(this.label);
  final String label;
}

/// Complete light + dsh-Go Deep-Slate dark (L = 0.23–0.25) token ladder.
@immutable
class GrassBagTokens extends ThemeExtension<GrassBagTokens> {
  const GrassBagTokens({
    required this.isDark,
    required this.accent,
    required this.bgTop,
    required this.bgBottom,
    required this.glowTopRight,
    required this.glowBottomLeft,
    required this.bgSolid,
    required this.bgGrouped,
    required this.sidebarDocked,
    required this.sidebarDrawerTop,
    required this.sidebarDrawerBottom,
    required this.card,
    required this.cardSolid,
    required this.fill1,
    required this.fill2,
    required this.sep,
    required this.sepStrong,
    required this.text,
    required this.text2,
    required this.text3,
    required this.primary,
    required this.primaryHi,
    required this.onPrimary,
    required this.primarySoft,
    required this.userBubble,
    required this.ok,
    required this.okSoft,
    required this.warn,
    required this.warnSoft,
    required this.err,
    required this.errSoft,
    required this.dusk,
    required this.duskSoft,
    required this.codeBg,
    required this.codeBar,
    required this.codeFg,
    required this.feather,
    required this.glassTint,
    required this.sheetTop,
    required this.sheetBottom,
  });

  final bool isDark;
  final GrassBagAccent accent;
  final Color bgTop;
  final Color bgBottom;
  final Color glowTopRight;
  final Color glowBottomLeft;
  final Color bgSolid;
  final Color bgGrouped;
  final Color sidebarDocked;
  final Color sidebarDrawerTop;
  final Color sidebarDrawerBottom;
  final Color card;
  final Color cardSolid;
  final Color fill1;
  final Color fill2;
  final Color sep;
  final Color sepStrong;
  final Color text;
  final Color text2;
  final Color text3;
  final Color primary;
  final Color primaryHi;
  final Color onPrimary;
  final Color primarySoft;
  final Color userBubble;
  final Color ok;
  final Color okSoft;
  final Color warn;
  final Color warnSoft;
  final Color err;
  final Color errSoft;
  final Color dusk;
  final Color duskSoft;
  final Color codeBg;
  final Color codeBar;
  final Color codeFg;
  final Color feather;
  final Color glassTint;
  final Color sheetTop;
  final Color sheetBottom;

  static GrassBagTokens of(BuildContext context) {
    return Theme.of(context).extension<GrassBagTokens>() ??
        GrassBagTokens.resolve(GrassBagAccent.teal, Brightness.light);
  }

  static GrassBagTokens resolve(
    GrassBagAccent accent,
    Brightness brightness, {
    bool highContrast = false,
  }) {
    final base = _resolveBase(accent, brightness);
    if (!highContrast) return base;
    // Apple HIG Increase Contrast token elevation: stronger hairline borders, firmer fills,
    // and boosted secondary/tertiary text luminance while preserving brand hue harmony.
    return GrassBagTokens(
      isDark: base.isDark,
      accent: base.accent,
      bgTop: base.bgTop,
      bgBottom: base.bgBottom,
      glowTopRight: base.glowTopRight,
      glowBottomLeft: base.glowBottomLeft,
      bgSolid: base.bgSolid,
      bgGrouped: base.bgGrouped,
      sidebarDocked: base.sidebarDocked,
      sidebarDrawerTop: base.sidebarDrawerTop,
      sidebarDrawerBottom: base.sidebarDrawerBottom,
      card: base.cardSolid,
      cardSolid: base.cardSolid,
      fill1: base.isDark ? const Color(0x28FFFFFF) : const Color(0x24162E42),
      fill2: base.isDark ? const Color(0x38FFFFFF) : const Color(0x34162E42),
      sep: base.isDark ? const Color(0x42FFFFFF) : const Color(0x4A162E42),
      sepStrong: base.isDark ? const Color(0x66FFFFFF) : const Color(0x6E162E42),
      text: base.text,
      text2: Color.lerp(base.text2, base.text, 0.35)!,
      text3: Color.lerp(base.text3, base.text, 0.45)!,
      primary: base.primary,
      primaryHi: base.primaryHi,
      onPrimary: base.onPrimary,
      primarySoft: base.primary.withValues(alpha: base.isDark ? 0.32 : 0.24),
      userBubble: base.userBubble,
      ok: base.ok,
      okSoft: base.ok.withValues(alpha: base.isDark ? 0.30 : 0.22),
      warn: base.warn,
      warnSoft: base.warn.withValues(alpha: base.isDark ? 0.32 : 0.24),
      err: base.err,
      errSoft: base.err.withValues(alpha: base.isDark ? 0.30 : 0.22),
      dusk: base.dusk,
      duskSoft: base.dusk.withValues(alpha: base.isDark ? 0.30 : 0.22),
      codeBg: base.codeBg,
      codeBar: base.codeBar,
      codeFg: base.codeFg,
      feather: base.feather,
      glassTint: base.cardSolid,
      sheetTop: base.cardSolid,
      sheetBottom: base.bgSolid,
    );
  }

  static GrassBagTokens _resolveBase(GrassBagAccent accent, Brightness brightness) {
    final dark = brightness == Brightness.dark;
    if (!dark) {
      return switch (accent) {
        GrassBagAccent.teal => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.teal,
            bgTop: Color(0xFFF2F6FB),
            bgBottom: Color(0xFFEEF3F9),
            glowTopRight: Color(0x6490C5EC),
            glowBottomLeft: Color(0x56B9C9EC),
            bgSolid: Color(0xFFF4F7FB),
            bgGrouped: Color(0xFFEDF2F8),
            sidebarDocked: Color(0xD8F1F6FB),
            sidebarDrawerTop: Color(0xF7F8FBFE),
            sidebarDrawerBottom: Color(0xF8F0F5FA),
            card: Color(0xEEFFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x11162E42),
            fill2: Color(0x1B162E42),
            sep: Color(0x1B162E42),
            sepStrong: Color(0x2C162E42),
            text: Color(0xFF0F1D29),
            text2: Color(0xFF3A4F61),
            text3: Color(0xFF506678),
            primary: Color(0xFF1F5F87),
            primaryHi: Color(0xFF266E9E),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x201F5F87),
            userBubble: Color(0xFFDAEBF8),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFAD312D),
            errSoft: Color(0x1FAD312D),
            dusk: Color(0xFF6B5B8E),
            duskSoft: Color(0x216B5B8E),
            codeBg: Color(0xFFF3F7FC),
            codeBar: Color(0xFFE8F0F8),
            codeFg: Color(0xFF142436),
            feather: Color(0xFFF2F6FB),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4F9FCFE),
            sheetBottom: Color(0xF8F2F6FB),
          ),
        GrassBagAccent.mist => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.mist,
            bgTop: Color(0xFFF3F5FC),
            bgBottom: Color(0xFFEFF2FA),
            glowTopRight: Color(0x52ABC3FC),
            glowBottomLeft: Color(0x4AD5CBEB),
            bgSolid: Color(0xFFF5F7FC),
            bgGrouped: Color(0xFFEEF1F9),
            sidebarDocked: Color(0xD8F1F4FB),
            sidebarDrawerTop: Color(0xF6F7F9FE),
            sidebarDrawerBottom: Color(0xF8F1F3FA),
            card: Color(0xEEFFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x101A2340),
            fill2: Color(0x1A1A2340),
            sep: Color(0x1B1A2340),
            sepStrong: Color(0x2B1A2340),
            text: Color(0xFF1B2233),
            text2: Color(0xFF4C556B),
            text3: Color(0xFF586278),
            primary: Color(0xFF3E59A6),
            primaryHi: Color(0xFF4562B5),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x203E59A6),
            userBubble: Color(0xFFDDE6FD),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFA6302C),
            errSoft: Color(0x1FA6302C),
            dusk: Color(0xFF726291),
            duskSoft: Color(0x21726291),
            codeBg: Color(0xFFF4F6FC),
            codeBar: Color(0xFFEAEFFA),
            codeFg: Color(0xFF192236),
            feather: Color(0xFFF3F5FC),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4F8FAFE),
            sheetBottom: Color(0xF8F1F4FB),
          ),
        GrassBagAccent.moss => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.moss,
            bgTop: Color(0xFFF2F7F5),
            bgBottom: Color(0xFFEEF4F2),
            glowTopRight: Color(0x4EA3CEC8),
            glowBottomLeft: Color(0x44B9D7E3),
            bgSolid: Color(0xFFF4F8F7),
            bgGrouped: Color(0xFFEDF3F1),
            sidebarDocked: Color(0xD8F0F6F4),
            sidebarDrawerTop: Color(0xF6F7FBFA),
            sidebarDrawerBottom: Color(0xF8F0F6F5),
            card: Color(0xEEFFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x10122A27),
            fill2: Color(0x1A122A27),
            sep: Color(0x1B122A27),
            sepStrong: Color(0x2B122A27),
            text: Color(0xFF1C2726),
            text2: Color(0xFF4C5C5A),
            text3: Color(0xFF526260),
            primary: Color(0xFF23635C),
            primaryHi: Color(0xFF2B756D),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x1E23635C),
            userBubble: Color(0xFFDAEBE9),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFA6302C),
            errSoft: Color(0x1FA6302C),
            dusk: Color(0xFF726291),
            duskSoft: Color(0x21726291),
            codeBg: Color(0xFFF2F7F6),
            codeBar: Color(0xFFE7F1EE),
            codeFg: Color(0xFF182927),
            feather: Color(0xFFF2F7F5),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4F9FCFB),
            sheetBottom: Color(0xF8F2F6F5),
          ),
        GrassBagAccent.dusk => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.dusk,
            bgTop: Color(0xFFF5F2FA),
            bgBottom: Color(0xFFF1EEF8),
            glowTopRight: Color(0x50C8BDE1),
            glowBottomLeft: Color(0x44E6C7D7),
            bgSolid: Color(0xFFF7F5FB),
            bgGrouped: Color(0xFFEFEBF6),
            sidebarDocked: Color(0xD8F3EFF9),
            sidebarDrawerTop: Color(0xF6F9F7FD),
            sidebarDrawerBottom: Color(0xF8F3F0F8),
            card: Color(0xEEFFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x10231C30),
            fill2: Color(0x1A231C30),
            sep: Color(0x1B231C30),
            sepStrong: Color(0x2B231C30),
            text: Color(0xFF211C2B),
            text2: Color(0xFF534B61),
            text3: Color(0xFF5D566C),
            primary: Color(0xFF615183),
            primaryHi: Color(0xFF6A5991),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x20615183),
            userBubble: Color(0xFFE8E3F2),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFA6302C),
            errSoft: Color(0x1FA6302C),
            dusk: Color(0xFF726291),
            duskSoft: Color(0x21726291),
            codeBg: Color(0xFFF6F4FA),
            codeBar: Color(0xFFEDE8F6),
            codeFg: Color(0xFF221C30),
            feather: Color(0xFFF5F2FA),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4FAF8FC),
            sheetBottom: Color(0xF8F3F0F8),
          ),
        GrassBagAccent.amber => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.amber,
            bgTop: Color(0xFFF8F4EE),
            bgBottom: Color(0xFFF5EFE7),
            glowTopRight: Color(0x4CDCBE9D),
            glowBottomLeft: Color(0x42EAC8C1),
            bgSolid: Color(0xFFF9F6F1),
            bgGrouped: Color(0xFFF3EDE4),
            sidebarDocked: Color(0xD8F6F0E8),
            sidebarDrawerTop: Color(0xF6FBF8F4),
            sidebarDrawerBottom: Color(0xF8F5F0EA),
            card: Color(0xEEFFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x102E2214),
            fill2: Color(0x1A2E2214),
            sep: Color(0x1B2E2214),
            sepStrong: Color(0x2B2E2214),
            text: Color(0xFF292118),
            text2: Color(0xFF5D5245),
            text3: Color(0xFF665B4E),
            primary: Color(0xFF7D5726),
            primaryHi: Color(0xFF8A602A),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x1E7D5726),
            userBubble: Color(0xFFEFE4D6),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFA6302C),
            errSoft: Color(0x1FA6302C),
            dusk: Color(0xFF726291),
            duskSoft: Color(0x21726291),
            codeBg: Color(0xFFF8F4EE),
            codeBar: Color(0xFFF0E9DF),
            codeFg: Color(0xFF2B2218),
            feather: Color(0xFFF8F4EE),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4FBF8F4),
            sheetBottom: Color(0xF8F5F0EA),
          ),
        GrassBagAccent.graphite => const GrassBagTokens(
            isDark: false,
            accent: GrassBagAccent.graphite,
            bgTop: Color(0xFFF2F3F6),
            bgBottom: Color(0xFFEEF0F3),
            glowTopRight: Color(0x24B8BEC8),
            glowBottomLeft: Color(0x1EC8CDD6),
            bgSolid: Color(0xFFF4F5F7),
            bgGrouped: Color(0xFFECEEF2),
            sidebarDocked: Color(0xD8EFF1F4),
            sidebarDrawerTop: Color(0xF6F8F9FB),
            sidebarDrawerBottom: Color(0xF8F1F2F5),
            card: Color(0xF0FFFFFF),
            cardSolid: Color(0xFFFFFFFF),
            fill1: Color(0x10191B1E),
            fill2: Color(0x1A191B1E),
            sep: Color(0x1B191B1E),
            sepStrong: Color(0x2B191B1E),
            text: Color(0xFF191B1E),
            text2: Color(0xFF4F535B),
            text3: Color(0xFF5D626D),
            primary: Color(0xFF2C2E32),
            primaryHi: Color(0xFF4B4F56),
            onPrimary: Color(0xFFFFFFFF),
            primarySoft: Color(0x182C2E32),
            userBubble: Color(0xFFE3E6EB),
            ok: Color(0xFF117A4B),
            okSoft: Color(0x1F117A4B),
            warn: Color(0xFF9A5508),
            warnSoft: Color(0x24C47612),
            err: Color(0xFFA6302C),
            errSoft: Color(0x1FA6302C),
            dusk: Color(0xFF726291),
            duskSoft: Color(0x21726291),
            codeBg: Color(0xFFF3F4F6),
            codeBar: Color(0xFFE9ECEF),
            codeFg: Color(0xFF1A1D21),
            feather: Color(0xFFF2F3F6),
            glassTint: Color(0xB8FFFFFF),
            sheetTop: Color(0xF4F8F9FB),
            sheetBottom: Color(0xF8F1F2F5),
          ),
      };
    }

    // LUMINOUS MIDNIGHT-SLATE DARK MODE:
    // - Calm deep base (`bgTop` only +2 RGB steps above `bgSolid`; luminance > 0.012, zero pitch-black glare)
    //   so elevated Layer-1 cards (`cardSolid`) and Layer-2 Liquid Glass step cleanly UP in luminance
    //   even at the very top of screens, while giving curved paraxial lenses rich depth to refract.
    return switch (accent) {
      GrassBagAccent.teal => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.teal,
          bgTop: Color(0xFF1B2333),
          bgBottom: Color(0xFF121824),
          glowTopRight: Color(0x404DA6E8),
          glowBottomLeft: Color(0x386B7FE3),
          bgSolid: Color(0xFF192130),
          bgGrouped: Color(0xFF161D2A),
          sidebarDocked: Color(0xF0141A26),
          sidebarDrawerTop: Color(0xF51E2636),
          sidebarDrawerBottom: Color(0xF8171E2B),
          card: Color(0xE0242D3E),
          cardSolid: Color(0xFF242D3E),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFEFF2F7),
          text2: Color(0xFFBAC4D4),
          text3: Color(0xFFA8B5C9),
          primary: Color(0xFF56B0EE),
          primaryHi: Color(0xFF7DC4F7),
          onPrimary: Color(0xFF0A1622),
          primarySoft: Color(0x2456B0EE),
          userBubble: Color(0xFF2D384B),
          ok: Color(0xFF46C98C),
          okSoft: Color(0x2646C98C),
          warn: Color(0xFFF0B24C),
          warnSoft: Color(0x26F0B24C),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF141820),
          codeBar: Color(0xFF1B202B),
          codeFg: Color(0xFFE6ECF5),
          feather: Color(0xFF1B2333),
          glassTint: Color(0xAD272D3A),
          sheetTop: Color(0xF5282F3C),
          sheetBottom: Color(0xF8212732),
        ),
      GrassBagAccent.mist => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.mist,
          bgTop: Color(0xFF1C2234),
          bgBottom: Color(0xFF121625),
          glowTopRight: Color(0x407B8DF5),
          glowBottomLeft: Color(0x384DA6E8),
          bgSolid: Color(0xFF1A2031),
          bgGrouped: Color(0xFF161C2B),
          sidebarDocked: Color(0xF0141927),
          sidebarDrawerTop: Color(0xF51E2437),
          sidebarDrawerBottom: Color(0xF8171C2C),
          card: Color(0xE0242B3F),
          cardSolid: Color(0xFF242B3F),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFEFF2F8),
          text2: Color(0xFFBAC2D6),
          text3: Color(0xFFA8B2CB),
          primary: Color(0xFF94A4FB),
          primaryHi: Color(0xFFA8B5FB),
          onPrimary: Color(0xFF0D1124),
          primarySoft: Color(0x2494A4FB),
          userBubble: Color(0xFF2E354C),
          ok: Color(0xFF46C98C),
          okSoft: Color(0x2646C98C),
          warn: Color(0xFFF0B24C),
          warnSoft: Color(0x26F0B24C),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF141722),
          codeBar: Color(0xFF1B1F2D),
          codeFg: Color(0xFFE6EAF5),
          feather: Color(0xFF1C2234),
          glassTint: Color(0xAD272C3B),
          sheetTop: Color(0xF5282E3E),
          sheetBottom: Color(0xF8212634),
        ),
      GrassBagAccent.moss => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.moss,
          bgTop: Color(0xFF1A2524),
          bgBottom: Color(0xFF111A19),
          glowTopRight: Color(0x3E48C78E),
          glowBottomLeft: Color(0x344DA6B8),
          bgSolid: Color(0xFF182322),
          bgGrouped: Color(0xFF151F1E),
          sidebarDocked: Color(0xF0131B1A),
          sidebarDrawerTop: Color(0xF51C2726),
          sidebarDrawerBottom: Color(0xF8161F1E),
          card: Color(0xE0222F2E),
          cardSolid: Color(0xFF222F2E),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFEEF3F2),
          text2: Color(0xFFB8C6C4),
          text3: Color(0xFFA5B9B5),
          primary: Color(0xFF48C78E),
          primaryHi: Color(0xFF6EDBA8),
          onPrimary: Color(0xFF0E2219),
          primarySoft: Color(0x2648C78E),
          userBubble: Color(0xFF283A37),
          ok: Color(0xFF48C78E),
          okSoft: Color(0x2648C78E),
          warn: Color(0xFFF0B24C),
          warnSoft: Color(0x26F0B24C),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF131918),
          codeBar: Color(0xFF1A2221),
          codeFg: Color(0xFFE4EFED),
          feather: Color(0xFF1A2524),
          glassTint: Color(0xAD252E2D),
          sheetTop: Color(0xF527302F),
          sheetBottom: Color(0xF8202827),
        ),
      GrassBagAccent.dusk => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.dusk,
          bgTop: Color(0xFF211F30),
          bgBottom: Color(0xFF161322),
          glowTopRight: Color(0x3EB48EF2),
          glowBottomLeft: Color(0x34E07A9A),
          bgSolid: Color(0xFF1F1D2E),
          bgGrouped: Color(0xFF1B1928),
          sidebarDocked: Color(0xF0171523),
          sidebarDrawerTop: Color(0xF5231F32),
          sidebarDrawerBottom: Color(0xF81B1828),
          card: Color(0xE029253A),
          cardSolid: Color(0xFF29253A),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFF1EFF7),
          text2: Color(0xFFC3BCD3),
          text3: Color(0xFFB8B1CC),
          primary: Color(0xFFC2AEFA),
          primaryHi: Color(0xFFD5C6FF),
          onPrimary: Color(0xFF1B1329),
          primarySoft: Color(0x26C2AEFA),
          userBubble: Color(0xFF342F47),
          ok: Color(0xFF46C98C),
          okSoft: Color(0x2646C98C),
          warn: Color(0xFFF0B24C),
          warnSoft: Color(0x26F0B24C),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF16141E),
          codeBar: Color(0xFF1E1B28),
          codeFg: Color(0xFFECE8F5),
          feather: Color(0xFF211F30),
          glassTint: Color(0xAD2A2736),
          sheetTop: Color(0xF52C2938),
          sheetBottom: Color(0xF824212F),
        ),
      GrassBagAccent.amber => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.amber,
          bgTop: Color(0xFF23201C),
          bgBottom: Color(0xFF171410),
          glowTopRight: Color(0x3CF0AE46),
          glowBottomLeft: Color(0x32D97B66),
          bgSolid: Color(0xFF211E1A),
          bgGrouped: Color(0xFF1C1915),
          sidebarDocked: Color(0xF0191613),
          sidebarDrawerTop: Color(0xF525211C),
          sidebarDrawerBottom: Color(0xF81D1A16),
          card: Color(0xE02C2822),
          cardSolid: Color(0xFF2C2822),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFF4F1EC),
          text2: Color(0xFFC9C2B8),
          text3: Color(0xFFB6AEA2),
          primary: Color(0xFFF0AE46),
          primaryHi: Color(0xFFF7C572),
          onPrimary: Color(0xFF241805),
          primarySoft: Color(0x26F0AE46),
          userBubble: Color(0xFF373128),
          ok: Color(0xFF46C98C),
          okSoft: Color(0x2646C98C),
          warn: Color(0xFFF0AE46),
          warnSoft: Color(0x26F0AE46),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF171613),
          codeBar: Color(0xFF201E1A),
          codeFg: Color(0xFFF0ECE6),
          feather: Color(0xFF23201C),
          glassTint: Color(0xAD2C2924),
          sheetTop: Color(0xF52E2B26),
          sheetBottom: Color(0xF826231F),
        ),
      GrassBagAccent.graphite => const GrassBagTokens(
          isDark: true,
          accent: GrassBagAccent.graphite,
          bgTop: Color(0xFF202229),
          bgBottom: Color(0xFF15161C),
          glowTopRight: Color(0x34A8B0BE),
          glowBottomLeft: Color(0x2A7A8291),
          bgSolid: Color(0xFF1E2027),
          bgGrouped: Color(0xFF191B21),
          sidebarDocked: Color(0xF017181E),
          sidebarDrawerTop: Color(0xF522242B),
          sidebarDrawerBottom: Color(0xF81A1C22),
          card: Color(0xE0282B34),
          cardSolid: Color(0xFF282B34),
          fill1: Color(0x14FFFFFF),
          fill2: Color(0x22FFFFFF),
          sep: Color(0x16FFFFFF),
          sepStrong: Color(0x26FFFFFF),
          text: Color(0xFFF1F2F5),
          text2: Color(0xFFC0C4CE),
          text3: Color(0xFFB5BAC8),
          primary: Color(0xFFD8DCE6),
          primaryHi: Color(0xFFFFFFFF),
          onPrimary: Color(0xFF18191D),
          primarySoft: Color(0x24D8DCE6),
          userBubble: Color(0xFF31343D),
          ok: Color(0xFF46C98C),
          okSoft: Color(0x2646C98C),
          warn: Color(0xFFF0B24C),
          warnSoft: Color(0x26F0B24C),
          err: Color(0xFFFF8582),
          errSoft: Color(0x26FF8582),
          dusk: Color(0xFFC2A2F7),
          duskSoft: Color(0x22C2A2F7),
          codeBg: Color(0xFF16171B),
          codeBar: Color(0xFF1E2025),
          codeFg: Color(0xFFECEEF2),
          feather: Color(0xFF202229),
          glassTint: Color(0xAD2A2C33),
          sheetTop: Color(0xF52C2E36),
          sheetBottom: Color(0xF824262C),
        ),
    };
  }

  static final Map<(GrassBagAccent, bool, int, int, int), ThemeData> _materialThemeCache =
      <(GrassBagAccent, bool, int, int, int), ThemeData>{};

  ThemeData toMaterialTheme() {
    final cacheKey = (accent, isDark, primary.toARGB32(), bgSolid.toARGB32(), sepStrong.toARGB32());
    final cached = _materialThemeCache[cacheKey];
    if (cached != null) return cached;
    final brightness = isDark ? Brightness.dark : Brightness.light;
    final scheme = ColorScheme(
      brightness: brightness,
      primary: primary,
      onPrimary: onPrimary,
      secondary: primary,
      onSecondary: onPrimary,
      error: err,
      onError: isDark ? const Color(0xFF2A0B0A) : Colors.white,
      surface: bgSolid,
      onSurface: text,
      surfaceContainerHighest: cardSolid,
      onSurfaceVariant: text2,
      outline: sepStrong,
      outlineVariant: sep,
    );
    // On Flutter Web (CanvasKit), bind every Material & Cupertino text style to the
    // self-hosted `'Roboto'` CJK variable font in `FontManifest.json`. Without this,
    // macOS/iOS browsers resolve `CupertinoSystemText` / system families that are absent
    // from `SkiaFontCollection.familyToFontMap`, causing `FontFallbackManager` to retry
    // `fonts.gstatic.com` chunks and re-parse fonts (`sfnt_init_face`) on every frame!
    const webFontFamily = kIsWeb ? 'Roboto' : null;
    const webFontFallback = kIsWeb ? <String>['Roboto'] : null;
    final rawTextTheme = (isDark ? Typography.material2021().white : Typography.material2021().black)
        .apply(
          bodyColor: text,
          displayColor: text,
          fontFamily: webFontFamily,
          fontFamilyFallback: webFontFallback,
        );
    // Apply Apple HIG SF Pro tracking metrics instead of Material Roboto positive letter-spacing:
    final baseTextTheme = rawTextTheme.copyWith(
      displayLarge: rawTextTheme.displayLarge?.copyWith(letterSpacing: -0.70, height: 1.12),
      displayMedium: rawTextTheme.displayMedium?.copyWith(letterSpacing: -0.55, height: 1.15),
      displaySmall: rawTextTheme.displaySmall?.copyWith(letterSpacing: -0.45, height: 1.18),
      headlineLarge: rawTextTheme.headlineLarge?.copyWith(letterSpacing: -0.45, height: 1.18),
      headlineMedium: rawTextTheme.headlineMedium?.copyWith(letterSpacing: -0.38, height: 1.22),
      headlineSmall: rawTextTheme.headlineSmall?.copyWith(letterSpacing: -0.32, height: 1.24),
      titleLarge: rawTextTheme.titleLarge?.copyWith(letterSpacing: -0.32, height: 1.24),
      titleMedium: rawTextTheme.titleMedium?.copyWith(letterSpacing: -0.20, height: 1.30),
      titleSmall: rawTextTheme.titleSmall?.copyWith(letterSpacing: -0.15, height: 1.32),
      bodyLarge: rawTextTheme.bodyLarge?.copyWith(letterSpacing: -0.20, height: 1.42),
      bodyMedium: rawTextTheme.bodyMedium?.copyWith(letterSpacing: -0.14, height: 1.40),
      bodySmall: rawTextTheme.bodySmall?.copyWith(letterSpacing: -0.06, height: 1.35),
      labelLarge: rawTextTheme.labelLarge?.copyWith(letterSpacing: -0.12, height: 1.28),
      labelMedium: rawTextTheme.labelMedium?.copyWith(letterSpacing: -0.05, height: 1.26),
      labelSmall: rawTextTheme.labelSmall?.copyWith(letterSpacing: 0.0, height: 1.24),
    );
    final built = ThemeData(
      useMaterial3: true,
      brightness: brightness,
      fontFamily: webFontFamily,
      fontFamilyFallback: webFontFallback,
      colorScheme: scheme,
      cupertinoOverrideTheme: CupertinoThemeData(
        brightness: brightness,
        primaryColor: primary,
        scaffoldBackgroundColor: bgSolid,
        textTheme: CupertinoTextThemeData(
          primaryColor: primary,
          textStyle: TextStyle(
            color: text,
            letterSpacing: -0.16,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          actionTextStyle: TextStyle(
            color: primary,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          tabLabelTextStyle: TextStyle(
            fontSize: 10,
            color: text2,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          navTitleTextStyle: TextStyle(
            fontSize: 16,
            fontWeight: FontWeight.w600,
            letterSpacing: -0.32,
            color: text,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          navLargeTitleTextStyle: TextStyle(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.65,
            color: text,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          pickerTextStyle: TextStyle(
            fontSize: 21,
            color: text,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
          dateTimePickerTextStyle: TextStyle(
            fontSize: 21,
            color: text,
            fontFamily: webFontFamily,
            fontFamilyFallback: webFontFallback,
          ),
        ),
      ),
      scaffoldBackgroundColor: bgSolid,
      dividerColor: sep,
      dividerTheme: DividerThemeData(
        color: sep,
        thickness: 0.5,
        space: 0.5,
      ),
      textSelectionTheme: TextSelectionThemeData(
        cursorColor: primary,
        selectionColor: primary.withValues(alpha: isDark ? 0.34 : 0.22),
        selectionHandleColor: primary,
      ),
      progressIndicatorTheme: ProgressIndicatorThemeData(
        color: primary,
        linearTrackColor: fill1,
        circularTrackColor: fill1,
        linearMinHeight: 5,
        borderRadius: BorderRadius.circular(999),
      ),
      sliderTheme: SliderThemeData(
        activeTrackColor: primary,
        inactiveTrackColor: fill2,
        thumbColor: Colors.white,
        overlayColor: primarySoft,
        trackHeight: 4,
      ),
      scrollbarTheme: ScrollbarThemeData(
        thickness: const WidgetStatePropertyAll(4),
        radius: const Radius.circular(999),
        thumbColor: WidgetStatePropertyAll(
          isDark ? Colors.white.withValues(alpha: 0.24) : Colors.black.withValues(alpha: 0.20),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: cardSolid,
        surfaceTintColor: Colors.transparent,
        shape: RoundedSuperellipseBorder(borderRadius: BorderRadius.circular(32)),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: sheetTop,
        surfaceTintColor: Colors.transparent,
        shape: const RoundedSuperellipseBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(32)),
        ),
      ),
      // Eliminate harsh Material 90-degree rectangular splash/highlight boxes on tap & long-press.
      splashFactory: NoSplash.splashFactory,
      splashColor: Colors.transparent,
      highlightColor: Colors.transparent,
      hoverColor: Colors.transparent,
      focusColor: Colors.transparent,
      tooltipTheme: TooltipThemeData(
        // Prevent Android/iOS 500ms touch long-press from hijacking custom long-press triggers
        // or popping up misaligned desktop hover-tooltips under the user's thumb (mouse hover still works!).
        triggerMode: TooltipTriggerMode.manual,
        waitDuration: const Duration(milliseconds: 650),
        padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6.5),
        textStyle: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w500,
          letterSpacing: -0.1,
          color: text,
          fontFamily: webFontFamily,
          fontFamilyFallback: webFontFallback,
        ),
        decoration: ShapeDecoration(
          gradient: LinearGradient(
            begin: Alignment.topLeft,
            end: Alignment.bottomRight,
            colors: isDark
                ? [
                    Color.lerp(sheetTop, Colors.white, 0.08)!.withValues(alpha: 0.90),
                    sheetTop.withValues(alpha: 0.84),
                  ]
                : [
                    Colors.white.withValues(alpha: 0.94),
                    sheetTop.withValues(alpha: 0.88),
                  ],
          ),
          shape: RoundedSuperellipseBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(
              color: Colors.white.withValues(alpha: isDark ? 0.22 : 0.86),
              width: 0.75,
            ),
          ),
          shadows: [
            BoxShadow(
              color: Colors.black.withValues(alpha: isDark ? 0.36 : 0.11),
              blurRadius: 14,
              offset: const Offset(0, 4),
            ),
          ],
        ),
      ),
      pageTransitionsTheme: const PageTransitionsTheme(
        builders: {
          TargetPlatform.android: CupertinoPageTransitionsBuilder(),
          TargetPlatform.iOS: CupertinoPageTransitionsBuilder(),
          TargetPlatform.macOS: _MacDesktopPageTransitionsBuilder(),
        },
      ),
      textTheme: baseTextTheme,
      extensions: [this],
    );
    if (_materialThemeCache.length < 32) {
      _materialThemeCache[cacheKey] = built;
    }
    return built;
  }

  @override
  GrassBagTokens copyWith({GrassBagAccent? accent, bool? isDark}) {
    return GrassBagTokens.resolve(
      accent ?? this.accent,
      (isDark ?? this.isDark) ? Brightness.dark : Brightness.light,
    );
  }

  @override
  GrassBagTokens lerp(covariant ThemeExtension<GrassBagTokens>? other, double t) {
    if (other is! GrassBagTokens) return this;
    Color c(Color a, Color b) => Color.lerp(a, b, t) ?? (t < 0.5 ? a : b);
    return GrassBagTokens(
      isDark: t < 0.5 ? isDark : other.isDark,
      accent: t < 0.5 ? accent : other.accent,
      bgTop: c(bgTop, other.bgTop),
      bgBottom: c(bgBottom, other.bgBottom),
      glowTopRight: c(glowTopRight, other.glowTopRight),
      glowBottomLeft: c(glowBottomLeft, other.glowBottomLeft),
      bgSolid: c(bgSolid, other.bgSolid),
      bgGrouped: c(bgGrouped, other.bgGrouped),
      sidebarDocked: c(sidebarDocked, other.sidebarDocked),
      sidebarDrawerTop: c(sidebarDrawerTop, other.sidebarDrawerTop),
      sidebarDrawerBottom: c(sidebarDrawerBottom, other.sidebarDrawerBottom),
      card: c(card, other.card),
      cardSolid: c(cardSolid, other.cardSolid),
      fill1: c(fill1, other.fill1),
      fill2: c(fill2, other.fill2),
      sep: c(sep, other.sep),
      sepStrong: c(sepStrong, other.sepStrong),
      text: c(text, other.text),
      text2: c(text2, other.text2),
      text3: c(text3, other.text3),
      primary: c(primary, other.primary),
      primaryHi: c(primaryHi, other.primaryHi),
      onPrimary: c(onPrimary, other.onPrimary),
      primarySoft: c(primarySoft, other.primarySoft),
      userBubble: c(userBubble, other.userBubble),
      ok: c(ok, other.ok),
      okSoft: c(okSoft, other.okSoft),
      warn: c(warn, other.warn),
      warnSoft: c(warnSoft, other.warnSoft),
      err: c(err, other.err),
      errSoft: c(errSoft, other.errSoft),
      dusk: c(dusk, other.dusk),
      duskSoft: c(duskSoft, other.duskSoft),
      codeBg: c(codeBg, other.codeBg),
      codeBar: c(codeBar, other.codeBar),
      codeFg: c(codeFg, other.codeFg),
      feather: c(feather, other.feather),
      glassTint: c(glassTint, other.glassTint),
      sheetTop: c(sheetTop, other.sheetTop),
      sheetBottom: c(sheetBottom, other.sheetBottom),
    );
  }
}

/// Single-pass GPU-efficient atmospheric canvas (`RepaintBoundary` + 1 `CustomPaint`)
/// replacing 6 stacked full-screen `DecoratedBox` layers (cuts GPU fill-rate by ~80%!)
/// while providing clean silk-wave depth that visibly refracts behind Liquid Glass!
class GrassBagCanvasBackground extends StatelessWidget {
  const GrassBagCanvasBackground({super.key});

  @override
  Widget build(BuildContext context) {
    final t = GrassBagTokens.of(context);
    return RepaintBoundary(
      child: CustomPaint(
        isComplex: true,
        willChange: false,
        painter: _AtmosphericSilkPainter.fromTokens(t),
      ),
    );
  }
}

/// Keeps the transparent Android status area on the same atmospheric canvas
/// as the conversation. Only the scrolling ink dissolves, without painting a
/// flat color over the page or asking the glass to sample a new backdrop pass.
/// Used at the origin of the full-width chat canvas, below its floating header.
class GrassBagCanvasStatusDissolve extends StatelessWidget {
  const GrassBagCanvasStatusDissolve({super.key, required this.statusInset});

  final double statusInset;

  @override
  Widget build(BuildContext context) {
    if (statusInset <= 0.0) return const SizedBox.shrink();
    return IgnorePointer(
      child: RepaintBoundary(
        child: CustomPaint(
          size: Size.fromHeight(statusInset + 52.0),
          isComplex: true,
          painter: _AtmosphericStatusDissolvePainter(
            background: _AtmosphericSilkPainter.fromTokens(GrassBagTokens.of(context)),
            pageSize: MediaQuery.sizeOf(context),
            statusInset: statusInset,
          ),
        ),
      ),
    );
  }
}

class _AtmosphericStatusDissolvePainter extends CustomPainter {
  const _AtmosphericStatusDissolvePainter({
    required this.background,
    required this.pageSize,
    required this.statusInset,
  });

  final _AtmosphericSilkPainter background;
  final Size pageSize;
  final double statusInset;

  static const _stops = [0.0, 0.10, 0.23, 0.38, 0.53, 0.68, 0.82, 0.93, 1.0];
  static final _mask = [
    for (final x in _stops)
      Colors.white.withValues(alpha: 1.0 - x * x * (3.0 - 2.0 * x)),
  ];

  @override
  void paint(Canvas canvas, Size size) {
    if (size.isEmpty || pageSize.isEmpty) return;
    final bounds = Offset.zero & size;
    // Cache only this small strip. No scroll listener, screenshot, sampler,
    // or whole-conversation saveLayer is involved. Painting with the *page*
    // dimensions preserves the exact positions of the ambient color pools.
    canvas.save();
    canvas.clipRect(bounds);
    canvas.saveLayer(bounds, Paint());
    background.paint(canvas, pageSize);
    canvas.drawRect(
      bounds,
      Paint()
        ..blendMode = BlendMode.dstIn
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: _mask,
          stops: _stops,
        ).createShader(Rect.fromLTRB(0, statusInset * 0.62, size.width, size.height)),
    );
    canvas.restore();
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _AtmosphericStatusDissolvePainter old) =>
      old.pageSize != pageSize ||
      old.statusInset != statusInset ||
      background.shouldRepaint(old.background);
}

class _AtmosphericSilkPainter extends CustomPainter {
  const _AtmosphericSilkPainter({
    required this.isDark,
    required this.bgTop,
    required this.bgSolid,
    required this.bgBottom,
    required this.glowTopRight,
    required this.glowBottomLeft,
  });

  factory _AtmosphericSilkPainter.fromTokens(GrassBagTokens t) =>
      _AtmosphericSilkPainter(
        isDark: t.isDark,
        bgTop: t.bgTop,
        bgSolid: t.bgSolid,
        bgBottom: t.bgBottom,
        glowTopRight: t.glowTopRight,
        glowBottomLeft: t.glowBottomLeft,
      );

  final bool isDark;
  final Color bgTop;
  final Color bgSolid;
  final Color bgBottom;
  final Color glowTopRight;
  final Color glowBottomLeft;

  @override
  void paint(Canvas canvas, Size size) {
    final w = size.width;
    final h = size.height;
    final rect = Offset.zero & size;

    // 1. Clean 3-stop vertical tonal gradient (anchored cleanly to `bgTop` at y=0 so
    // the status-bar cap blends seamlessly with zero horizontal seam!)
    canvas.drawRect(
      rect,
      Paint()
        ..shader = LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: [bgTop, bgSolid, bgBottom],
          stops: const [0.0, 0.52, 1.0],
        ).createShader(rect),
    );

    // 2. Whisper-subtle Apple iOS 26 atmospheric depth — restrained ambient silk pools
    //    keep Light Mode crisp & paper-clean (zero chalky dye flood!) and Dark Mode cards
    //    clearly elevated at the top of the screen, while placing gentle chromatic gradients
    //    behind top/bottom floating chrome so curved paraxial Liquid Glass visibly bends light.
    final longestSide = w > h ? w : h;
    final topGlowAlpha = (glowTopRight.a * (isDark ? 0.56 : 0.52)).clamp(0.0, isDark ? 0.24 : 0.26);
    final topSecondaryAlpha = (glowTopRight.a * (isDark ? 0.24 : 0.22)).clamp(0.0, 0.14);
    final midGlowAlpha = (glowTopRight.a * (isDark ? 0.20 : 0.24)).clamp(0.0, 0.14);
    final botGlowAlpha = (glowBottomLeft.a * (isDark ? 0.64 : 0.58)).clamp(0.0, isDark ? 0.28 : 0.30);
    final botSecondaryAlpha = (glowBottomLeft.a * (isDark ? 0.26 : 0.26)).clamp(0.0, 0.15);
    final topOrbCenter = Offset(w * 0.80, h * 0.10);
    final topOrbRadius = longestSide * 0.42;
    canvas.drawCircle(
      topOrbCenter,
      topOrbRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            glowTopRight.withValues(alpha: topGlowAlpha),
            glowTopRight.withValues(alpha: topSecondaryAlpha),
            glowTopRight.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.44, 1.0],
        ).createShader(Rect.fromCircle(center: topOrbCenter, radius: topOrbRadius)),
    );

    final midOrbCenter = Offset(w * 0.16, h * 0.48);
    final midOrbRadius = longestSide * 0.40;
    canvas.drawCircle(
      midOrbCenter,
      midOrbRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            glowTopRight.withValues(alpha: midGlowAlpha),
            glowBottomLeft.withValues(alpha: midGlowAlpha * 0.60),
            glowBottomLeft.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.46, 1.0],
        ).createShader(Rect.fromCircle(center: midOrbCenter, radius: midOrbRadius)),
    );

    final botOrbCenter = Offset(w * 0.22, h * 0.91);
    final botOrbRadius = longestSide * 0.42;
    canvas.drawCircle(
      botOrbCenter,
      botOrbRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            glowBottomLeft.withValues(alpha: botGlowAlpha),
            glowBottomLeft.withValues(alpha: botSecondaryAlpha),
            glowBottomLeft.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 0.45, 1.0],
        ).createShader(Rect.fromCircle(center: botOrbCenter, radius: botOrbRadius)),
    );

    // 3. Localized subtle caustic pools near top-left & bottom-right chrome zones (srcOver only,
    //    never BlendMode.plus top-wash!) so floating nav bars and composer refract crisp gradients.
    final topCausticCenter = Offset(w * 0.24, h * 0.08);
    final topCausticRadius = longestSide * 0.28;
    canvas.drawCircle(
      topCausticCenter,
      topCausticRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            glowBottomLeft.withValues(
              alpha: (glowBottomLeft.a * (isDark ? 0.28 : 0.30)).clamp(0.0, 0.14),
            ),
            glowBottomLeft.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 1.0],
        ).createShader(Rect.fromCircle(center: topCausticCenter, radius: topCausticRadius)),
    );

    final botCausticCenter = Offset(w * 0.78, h * 0.90);
    final botCausticRadius = longestSide * 0.30;
    canvas.drawCircle(
      botCausticCenter,
      botCausticRadius,
      Paint()
        ..shader = RadialGradient(
          colors: [
            glowTopRight.withValues(
              alpha: (glowTopRight.a * (isDark ? 0.30 : 0.34)).clamp(0.0, 0.16),
            ),
            glowTopRight.withValues(alpha: 0.0),
          ],
          stops: const [0.0, 1.0],
        ).createShader(Rect.fromCircle(center: botCausticCenter, radius: botCausticRadius)),
    );
  }

  @override
  bool shouldRepaint(covariant _AtmosphericSilkPainter old) =>
      old.isDark != isDark ||
      old.bgTop != bgTop ||
      old.bgSolid != bgSolid ||
      old.bgBottom != bgBottom ||
      old.glowTopRight != glowTopRight ||
      old.glowBottomLeft != glowBottomLeft;
}

class _MacDesktopPageTransitionsBuilder extends PageTransitionsBuilder {
  const _MacDesktopPageTransitionsBuilder();

  @override
  Widget buildTransitions<T>(
    PageRoute<T> route,
    BuildContext context,
    Animation<double> animation,
    Animation<double> secondaryAnimation,
    Widget child,
  ) {
    final curved = CurvedAnimation(
      parent: animation,
      curve: Curves.easeOutCubic,
      reverseCurve: Curves.easeInCubic,
    );
    return FadeTransition(
      opacity: curved,
      child: ScaleTransition(
        scale: Tween<double>(begin: 0.988, end: 1.0).animate(curved),
        child: child,
      ),
    );
  }
}
