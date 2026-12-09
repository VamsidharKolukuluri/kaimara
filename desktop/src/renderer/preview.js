// A Markdown file shown as it reads, beside its text.
import { marked } from 'marked';

const escape = t => String(t).replace(/&/g, '&amp;').replace(/</g, '&lt;').replace(/>/g, '&gt;').replace(/"/g, '&quot;');
// HTML written inside the Markdown is shown as text, never run or laid out.
marked.use({ gfm: true, breaks: false, renderer: { html: token => `<span class="raw">${escape(token.text)}</span>` } });

const IMAGE = /\.(png|jpe?g|gif|webp|svg|bmp|ico)$/i;

/**
 * Renders `text` into `host`. Links to the web keep their address (the page opens them in the
 * browser); pictures beside the file are shown; everything else that could load or run is dropped.
 * `fileUrl(relative)` gives the address of a picture next to the document, or null.
 */
export function renderMarkdown(host, text, fileUrl) {
  const template = document.createElement('template');
  template.innerHTML = marked.parse(text);
  for (const node of template.content.querySelectorAll('*')) {
    for (const attr of [...node.attributes]) if (/^on/i.test(attr.name) || attr.name === 'style') node.removeAttribute(attr.name);
    if (['SCRIPT', 'IFRAME', 'OBJECT', 'EMBED', 'LINK', 'STYLE', 'FORM'].includes(node.tagName)) { node.remove(); continue; }
    if (node.tagName === 'A') {
      const href = node.getAttribute('href') || '';
      if (/^(https?:|mailto:)/i.test(href)) { node.dataset.external = href; node.title = href; }
      else if (!href.startsWith('#')) node.dataset.dead = '1';
      node.removeAttribute('href');
    }
    if (node.tagName === 'IMG') {
      const src = node.getAttribute('src') || '';
      const local = !/^[a-z][a-z0-9+.-]*:/i.test(src) && IMAGE.test(src.split(/[?#]/)[0]) ? fileUrl(decodeURIComponent(src.split(/[?#]/)[0])) : null;
      if (local) node.setAttribute('src', local);
      else { const alt = document.createElement('span'); alt.className = 'img-missing'; alt.textContent = node.getAttribute('alt') || src; node.replaceWith(alt); }
    }
    if (node.tagName === 'INPUT') node.setAttribute('disabled', '');
  }
  host.replaceChildren(template.content);
}
