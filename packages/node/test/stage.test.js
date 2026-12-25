import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  isTest, bannerText, bannerHtml, stageBannerProps, inject, subject, stageTitle, stageMailPlugin,
} from '../src/stage.js';

const HTML = '<html><head><title>Shop</title></head><body class="x">hi</body></html>';

test('test unless OPS_CENTER_STAGE is exactly production', () => {
  assert.equal(isTest({}), true);
  for (const [v, want] of [['test', true], ['', true], ['staging', true], ['production', false]]) {
    assert.equal(isTest({ OPS_CENTER_STAGE: v }), want, v);
  }
});

test('the banner claims masked data only when the operator said so', () => {
  assert.equal(bannerText({ OPS_CENTER_STAGE: 'test' }), 'TEST');
  assert.equal(bannerText({ OPS_CENTER_STAGE: 'test', OPS_CENTER_TEST_DATA: 'masked' }), 'TEST: dati non reali / not real data');
});

test('banner after <body ...>, title prefixed once, production untouched', () => {
  const env = { OPS_CENTER_STAGE: 'test' };
  const out = inject(HTML, env);
  assert.match(out, /<body class="x"><div id="opscenter-stage-banner" role="status"[^>]*>TEST<\/div>hi/);
  assert.ok(out.includes('<title>[TEST] Shop</title>'));
  assert.equal(inject(out, env), out);
  assert.equal(inject('partial <div>', env), 'partial <div>');
  assert.equal(inject(HTML, { OPS_CENTER_STAGE: 'production' }), HTML);
  assert.equal(bannerHtml({ OPS_CENTER_STAGE: 'production' }), '');
});

test('React props for the root layout, null in production', () => {
  const p = stageBannerProps({ OPS_CENTER_STAGE: 'test' });
  assert.equal(p.id, 'opscenter-stage-banner');
  assert.equal(p.role, 'status');
  assert.equal(p.children, 'TEST');
  assert.equal(p.style.position, 'sticky');
  assert.equal(stageBannerProps({ OPS_CENTER_STAGE: 'production' }), null);
});

test('titles and mail subjects get [TEST] once, not in production', () => {
  const env = { OPS_CENTER_STAGE: 'test' };
  assert.equal(stageTitle('Shop', env), '[TEST] Shop');
  assert.equal(subject('[TEST] Hi', env), '[TEST] Hi');
  assert.equal(subject('Hi', { OPS_CENTER_STAGE: 'production' }), 'Hi');
});

test('the nodemailer compile plugin prefixes the subject', (t, done) => {
  const prev = process.env.OPS_CENTER_STAGE;
  process.env.OPS_CENTER_STAGE = 'test';
  t.after(() => { if (prev === undefined) delete process.env.OPS_CENTER_STAGE; else process.env.OPS_CENTER_STAGE = prev; });
  const mail = { data: { subject: 'Your booking' } };
  stageMailPlugin(mail, (err) => {
    assert.equal(err, undefined);
    assert.equal(mail.data.subject, '[TEST] Your booking');
    done();
  });
});
