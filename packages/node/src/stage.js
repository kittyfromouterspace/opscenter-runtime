// B-26: what OPS_CENTER_STAGE means for a page or a mail.
//
// Ops Center sets OPS_CENTER_STAGE to `production` for a live or platform
// project and `test` otherwise. Anything but `production`, unset included,
// counts as test: a forgotten setting then shows a banner on a real site,
// which someone notices at once, instead of a test site passing for the real
// one.
//
// Next.js (root layout, rendered per request: see the README):
//   <body><div {...stageBannerProps()} />...   or   inject(html) for raw HTML
//   metadata title: stageTitle('Shop')
// nodemailer: transporter.use('compile', stageMailPlugin)
//
// The banner says `TEST`, or `TEST: dati non reali / not real data` once the
// operator sets OPS_CENTER_TEST_DATA=masked after an anonymised copy has
// replaced the data. Everything is idempotent and a no-op in production.

const BANNER_ID = 'opscenter-stage-banner';
const PREFIX = '[TEST] ';
const STYLE = {
  position: 'sticky', top: '0', left: '0', right: '0', zIndex: '2147483647', margin: '0',
  padding: '6px 12px', background: '#9b111e', color: '#fff',
  font: '700 14px/1.4 system-ui,-apple-system,Segoe UI,Roboto,sans-serif',
  textAlign: 'center', letterSpacing: '.04em', textTransform: 'none',
};
const STYLE_ATTR = Object.entries(STYLE)
  .map(([k, v]) => `${k.replace(/[A-Z]/g, (c) => `-${c.toLowerCase()}`)}:${v}`)
  .join(';');

export function isTest(env = process.env) {
  return env.OPS_CENTER_STAGE !== 'production';
}

export function bannerText(env = process.env) {
  return env.OPS_CENTER_TEST_DATA === 'masked' ? 'TEST: dati non reali / not real data' : 'TEST';
}

/** The banner element as HTML; '' in production. */
export function bannerHtml(env = process.env) {
  if (!isTest(env)) return '';
  return `<div id="${BANNER_ID}" role="status" style="${STYLE_ATTR}">${bannerText(env)}</div>`;
}

/** Props for `<div {...stageBannerProps()} />` in a React root layout; null in production. */
export function stageBannerProps(env = process.env) {
  if (!isTest(env)) return null;
  return { id: BANNER_ID, role: 'status', style: { ...STYLE }, children: bannerText(env) };
}

/** Banner after `<body ...>` and `[TEST] ` in the title; unchanged in production or without `<body`. */
export function inject(html, env = process.env) {
  if (!isTest(env) || html.includes(`id="${BANNER_ID}"`) || !/<body\b/i.test(html)) return html;
  const banner = bannerHtml(env);
  return html
    .replace(/<body\b[^>]*>/i, (m) => m + banner)
    .replace(/(<title\b[^>]*>)(?!\[TEST\] )/i, (_m, open) => open + PREFIX);
}

/** `[TEST] ` before a page title on a test site, once. */
export function stageTitle(title, env = process.env) {
  return subject(title, env);
}

/** `[TEST] ` before a mail subject on a test site, once. */
export function subject(text, env = process.env) {
  return isTest(env) && !String(text).startsWith(PREFIX) ? PREFIX + text : text;
}

/** nodemailer `compile` plugin: `transporter.use('compile', stageMailPlugin)`. */
export function stageMailPlugin(mail, callback) {
  if (mail && mail.data && typeof mail.data.subject === 'string') {
    mail.data.subject = subject(mail.data.subject);
  }
  callback();
}
