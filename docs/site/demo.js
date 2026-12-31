'use strict';

const stage = document.querySelector('.stage');
const note = document.querySelector('.window');
const move = document.querySelector('#move');
const copy = document.querySelector('#copy-command');
const language = document.querySelector('#language');
const setupLink = document.querySelector('#setup-link');
const englishGuide = setupLink.href;
const packageLink = document.querySelector('#package-link');
const englishPackages = packageLink.href;
const reduced = matchMedia('(prefers-reduced-motion: reduce)');
const translations = [...document.querySelectorAll('[data-zh]')].map((el) => [el, el.textContent]);
let chinese = (new URLSearchParams(location.search).get('lang') || navigator.language).startsWith('zh');
let onPad = false;
let progress = 0;
let drag = null;
let animation = 0;
let autoplay = 0;

function updateMoveLabel() {
  const names = chinese ? ['移到 iPad', '移回 Mac'] : ['Move to iPad', 'Move to Mac'];
  move.querySelector('span').textContent = names[Number(onPad)];
  move.classList.toggle('back', onPad);
}

function translate() {
  document.documentElement.lang = chinese ? 'zh-CN' : 'en';
  document.title = chinese
    ? 'OmniDisplay · 用 iPad 扩展 Mac 桌面'
    : 'OmniDisplay · A second Mac display on your iPad';
  language.textContent = chinese ? 'English' : '中文';
  language.lang = chinese ? 'en' : 'zh';
  for (const [el, english] of translations) el.textContent = chinese ? el.dataset.zh : english;
  setupLink.href = chinese ? englishGuide.replace('06-quickstart.md', 'quickstart-zh.md') : englishGuide;
  packageLink.href = chinese ? englishPackages.replace('packages.md', 'packages-zh.md') : englishPackages;
  updateMoveLabel();
}

language.addEventListener('click', () => {
  chinese = !chinese;
  translate();
  const next = new URL(location.href);
  next.searchParams.set('lang', chinese ? 'zh' : 'en');
  history.replaceState(null, '', next);
});

// Positions are fractions of the illustrated workspace. The shared clip path
// masks the part of the window that crosses the two screen bezels.
function place(value) {
  progress = Math.max(0, Math.min(1, value));
  note.style.left = 11 + 56.25 * progress + '%';
  note.style.top = 18 + 20 * progress + '%';
  note.style.transform = 'none';
}

function settle(pad, duration = 650) {
  clearTimeout(autoplay);
  cancelAnimationFrame(animation);
  onPad = pad;
  updateMoveLabel();
  const target = Number(pad);
  const initial = progress;
  if (reduced.matches || initial === target) return place(target);
  const start = performance.now();
  function tick(time) {
    const t = Math.min(1, Math.max(0, (time - start) / duration));
    place(initial + (target - initial) * t * t * (3 - 2 * t));
    if (t < 1) animation = requestAnimationFrame(tick);
  }
  animation = requestAnimationFrame(tick);
}

move.addEventListener('click', () => settle(!onPad));
note.addEventListener('pointerdown', (event) => {
  if (!event.isPrimary || event.button !== 0) return;
  clearTimeout(autoplay);
  cancelAnimationFrame(animation);
  drag = { id: event.pointerId, start: event.clientX, from: progress };
  note.setPointerCapture(event.pointerId);
});
note.addEventListener('pointermove', (event) => {
  if (drag?.id !== event.pointerId) return;
  place(drag.from + (event.clientX - drag.start) / (stage.clientWidth * 0.5625));
});
note.addEventListener('lostpointercapture', (event) => {
  if (drag?.id !== event.pointerId) return;
  drag = null;
  settle(progress >= 0.5, 230);
});

let resetCopy;
copy.addEventListener('click', async () => {
  const code = document.querySelector('.terminal code');
  const label = copy.querySelector('span');
  try {
    await navigator.clipboard.writeText(code.textContent);
    label.textContent = chinese ? '已复制' : 'Copied';
  } catch {
    const range = document.createRange();
    range.selectNodeContents(code);
    const selection = window.getSelection();
    selection.removeAllRanges();
    selection.addRange(range);
    label.textContent = chinese ? '请手动复制' : 'Copy selection';
  }
  clearTimeout(resetCopy);
  resetCopy = setTimeout(() => {
    label.textContent = chinese ? '复制' : 'Copy';
  }, 2300);
});

translate();
place(0);
if (!reduced.matches) autoplay = setTimeout(() => settle(true, 1500), 1700);
