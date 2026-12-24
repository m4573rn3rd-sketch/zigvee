// Reads attached files in the window: text and code, PDF text, and downscaled pictures. Nothing is uploaded anywhere.
"use strict";

const MAX_TEXT_FILE = 512 * 1024;
const MAX_PDF_FILE = 40 * 1024 * 1024;

async function readTextFile(file) {
  if (file.size > MAX_TEXT_FILE) throw new Error(`${file.name} is larger than 512 KB.`);
  const bytes = new Uint8Array(await file.arrayBuffer());
  if (bytes[0] === 0xff && bytes[1] === 0xfe) return new TextDecoder("utf-16le").decode(bytes);
  if (bytes[0] === 0xfe && bytes[1] === 0xff) return new TextDecoder("utf-16be").decode(bytes);
  if (bytes.subarray(0, 8000).includes(0)) throw new Error(`${file.name} is not a text file, so the model cannot read it.`);
  try { return new TextDecoder("utf-8", { fatal: true }).decode(bytes); } catch { return new TextDecoder("windows-1252").decode(bytes); }
}

/// Pictures are resized to at most 1600 px and sent as JPEG, which every provider accepts.
async function readPicture(file) {
  const bitmap = await createImageBitmap(file).catch(() => { throw new Error(`${file.name} could not be opened as a picture.`); });
  const scale = Math.min(1, 1600 / Math.max(bitmap.width, bitmap.height));
  if (scale === 1 && file.size < 1500000 && /^image\/(png|jpeg)$/.test(file.type)) {
    bitmap.close();
    return { mime: file.type, base64: await blobToBase64(file), name: file.name };
  }
  const canvas = new OffscreenCanvas(Math.max(1, Math.round(bitmap.width * scale)), Math.max(1, Math.round(bitmap.height * scale)));
  const context = canvas.getContext("2d");
  context.fillStyle = "#fff"; // transparent areas would turn black in a JPEG
  context.fillRect(0, 0, canvas.width, canvas.height);
  context.drawImage(bitmap, 0, 0, canvas.width, canvas.height);
  bitmap.close();
  return { mime: "image/jpeg", base64: await blobToBase64(await canvas.convertToBlob({ type: "image/jpeg", quality: 0.85 })), name: file.name };
}
function blobToBase64(blob) {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => resolve(String(reader.result).split(",")[1] || "");
    reader.onerror = () => reject(reader.error);
    reader.readAsDataURL(blob);
  });
}

// ---------- PDF text ----------
// A small reader for text PDFs: objects, object streams, Flate data, page tree, and ToUnicode font maps.
// Scanned pages hold no text, encrypted files are refused.
class PdfRef { constructor(id) { this.id = id; } }
class PdfName { constructor(name) { this.name = name; } }
class PdfOp { constructor(op) { this.op = op; } }
const pdfSpace = (c) => c === 32 || (c >= 9 && c <= 13) || c === 0;
const pdfDelimiter = (c) => "()<>[]{}/%".includes(String.fromCharCode(c));

class PdfParser {
  constructor(bytes, at = 0, end = bytes.length) { this.b = bytes; this.i = at; this.end = end; this.depth = 0; }
  skip() {
    while (this.i < this.end) {
      if (pdfSpace(this.b[this.i])) this.i++;
      else if (this.b[this.i] === 37) { while (this.i < this.end && this.b[this.i] !== 10 && this.b[this.i] !== 13) this.i++; }
      else return;
    }
  }
  word() {
    const start = this.i;
    while (this.i < this.end && !pdfSpace(this.b[this.i]) && !pdfDelimiter(this.b[this.i])) this.i++;
    return String.fromCharCode(...this.b.subarray(start, Math.min(this.i, start + 200)));
  }
  /// Next value, a PdfOp for operators, or undefined at the end. Strings come back as byte arrays.
  next() {
    this.skip();
    if (this.i >= this.end) return undefined;
    const c = this.b[this.i];
    if (c === 47) { this.i++; return new PdfName(this.word().replace(/#([0-9a-f]{2})/gi, (_, h) => String.fromCharCode(parseInt(h, 16)))); }
    if (c === 40) return this.literal();
    if (c === 60 && this.b[this.i + 1] === 60) return this.dictionary();
    if (c === 60) return this.hex();
    if (c === 91) {
      this.i++;
      const list = [];
      if (++this.depth > 60) throw new Error("PDF nesting is too deep.");
      for (;;) {
        this.skip();
        if (this.i >= this.end || this.b[this.i] === 93) { this.i++; break; }
        const value = this.next();
        if (value === undefined) break;
        if (value instanceof PdfOp && value.op === "R" && list.length > 1) { const id = list[list.length - 2]; list.length -= 2; list.push(new PdfRef(id)); } else list.push(value);
      }
      this.depth--;
      return list;
    }
    if (pdfDelimiter(c)) { this.i++; return new PdfOp(String.fromCharCode(c)); }
    const word = this.word();
    if (/^[+-]?(\d+\.?\d*|\.\d+)$/.test(word)) return Number(word);
    if (word === "true") return true;
    if (word === "false") return false;
    if (word === "null") return null;
    return new PdfOp(word);
  }
  dictionary() {
    this.i += 2;
    const out = {};
    if (++this.depth > 60) throw new Error("PDF nesting is too deep.");
    let values = [];
    let key = null;
    const store = () => { if (key !== null) out[key] = values[0]; values = []; };
    for (;;) {
      this.skip();
      if (this.i >= this.end) break;
      if (this.b[this.i] === 62) { this.i += 2; break; }
      const value = this.next();
      if (value instanceof PdfName && (key === null || values.length)) { store(); key = value.name; }
      else if (value instanceof PdfOp && value.op === "R" && values.length > 1) values = [new PdfRef(values[values.length - 2])];
      else values.push(value);
    }
    store();
    this.depth--;
    return out;
  }
  literal() {
    const out = [];
    let depth = 1;
    this.i++;
    while (this.i < this.end) {
      let c = this.b[this.i++];
      if (c === 92) {
        c = this.b[this.i++];
        const simple = { 110: 10, 114: 13, 116: 9, 98: 8, 102: 12 }[c];
        if (simple !== undefined) out.push(simple);
        else if (c >= 48 && c <= 55) {
          let value = c - 48;
          for (let n = 0; n < 2 && this.b[this.i] >= 48 && this.b[this.i] <= 55; n++) value = value * 8 + this.b[this.i++] - 48;
          out.push(value & 255);
        } else if (c === 13) { if (this.b[this.i] === 10) this.i++; } else if (c !== 10) out.push(c);
        continue;
      }
      if (c === 40) depth++;
      if (c === 41 && --depth === 0) break;
      out.push(c);
    }
    return Uint8Array.from(out);
  }
  hex() {
    let digits = "";
    this.i++;
    while (this.i < this.end && this.b[this.i] !== 62) { const ch = String.fromCharCode(this.b[this.i++]); if (/[0-9a-f]/i.test(ch)) digits += ch; }
    this.i++;
    if (digits.length % 2) digits += "0";
    return Uint8Array.from(digits.match(/../g) || [], (pair) => parseInt(pair, 16));
  }
}

async function pdfInflate(data) {
  // Read chunk by chunk: PDFs often have stray bytes after the zlib data, which only fail once everything useful has arrived.
  const reader = new Blob([data]).stream().pipeThrough(new DecompressionStream("deflate")).getReader();
  const chunks = [];
  let size = 0;
  try {
    for (;;) {
      const { value, done } = await reader.read();
      if (done) break;
      chunks.push(value);
      size += value.length;
      if (size > 100 * 1024 * 1024) break;
    }
  } catch (error) { if (!size) throw error; }
  const out = new Uint8Array(size);
  let at = 0;
  for (const chunk of chunks) { out.set(chunk, at); at += chunk.length; }
  return out;
}

class PdfDocument {
  constructor(bytes) { this.bytes = bytes; this.objects = new Map(); }
  get(value) {
    for (let hops = 0; value instanceof PdfRef && hops < 20; hops++) value = this.objects.get(value.id);
    return value;
  }
  async open() {
    const text = new TextDecoder("latin1").decode(this.bytes);
    if (!text.slice(0, 1024).includes("%PDF-")) throw new Error("This is not a PDF file.");
    if (/\/Encrypt\s+\d+\s+\d+\s+R/.test(text)) throw new Error("This PDF is protected, so its text cannot be read.");
    const pattern = /(?:^|[\s>])(\d+)\s+\d+\s+obj\b/g;
    let match;
    while ((match = pattern.exec(text))) {
      const parser = new PdfParser(this.bytes, pattern.lastIndex);
      let value;
      try { value = parser.next(); } catch { continue; }
      if (value && typeof value === "object" && value.constructor === Object) {
        parser.skip();
        if (text.startsWith("stream", parser.i)) {
          let start = parser.i + 6;
          if (this.bytes[start] === 13) start++;
          if (this.bytes[start] === 10) start++;
          value.__start = start;
          const direct = typeof value.Length === "number" ? start + value.Length : -1;
          const end = direct > 0 && /^\s*endstream/.test(text.slice(direct, direct + 20)) ? direct : text.indexOf("endstream", start);
          value.__end = end < 0 ? this.bytes.length : end;
          pattern.lastIndex = value.__end;
        }
      }
      this.objects.set(Number(match[1]), value); // later copies of an object replace earlier ones (incremental saves)
    }
    for (const value of [...this.objects.values()]) {
      if (!value || !(value.Type instanceof PdfName) || value.Type.name !== "ObjStm") continue;
      const data = await this.stream(value).catch(() => null);
      if (!data) continue;
      const header = new PdfParser(data);
      const index = [];
      for (let n = 0; n < this.get(value.N); n++) index.push([header.next(), header.next()]);
      for (const [id, offset] of index) {
        if (this.objects.has(id)) continue;
        try { this.objects.set(id, new PdfParser(data, this.get(value.First) + offset).next()); } catch { /* skip a damaged object */ }
      }
    }
    return this;
  }
  async stream(object) {
    let data = this.bytes.subarray(object.__start, object.__end);
    const filters = [this.get(object.Filter)].flat().filter(Boolean).map((f) => this.get(f).name);
    for (const filter of filters) {
      if (filter === "FlateDecode" || filter === "Fl") data = await pdfInflate(data);
      else if (filter === "ASCIIHexDecode") data = new PdfParser(Uint8Array.from([60, ...data])).hex();
      else throw new Error("Unsupported PDF filter " + filter);
    }
    return data;
  }
  pages() {
    const out = [];
    const seen = new Set();
    const walk = (ref, inherited) => {
      const node = this.get(ref);
      if (!node || seen.has(node)) return;
      seen.add(node);
      const resources = node.Resources ? this.get(node.Resources) : inherited;
      if (Array.isArray(this.get(node.Kids))) this.get(node.Kids).forEach((kid) => walk(kid, resources));
      else if (node.Type instanceof PdfName && node.Type.name === "Page") out.push({ node, resources });
    };
    for (const value of this.objects.values()) if (value && value.Type instanceof PdfName && value.Type.name === "Catalog") walk(value.Pages);
    if (!out.length) for (const value of this.objects.values()) if (value && value.Type instanceof PdfName && value.Type.name === "Page") out.push({ node: value, resources: this.get(value.Resources) });
    return out;
  }
  async font(object) {
    if (!object) return null;
    if (object.__map !== undefined) return object.__map;
    const type0 = object.Subtype instanceof PdfName && object.Subtype.name === "Type0";
    const font = { width: type0 ? 2 : 1, map: null };
    const cmap = this.get(object.ToUnicode);
    if (cmap && cmap.__start) {
      try { font.map = this.cmap(await this.stream(cmap)); } catch { /* fall back to plain bytes */ }
    }
    font.widths = new Map();
    font.fallback = type0 ? 1000 : 500;
    const list = (value) => { const found = this.get(value); return Array.isArray(found) ? found.map((v) => this.get(v)) : []; };
    if (type0) {
      const child = this.get(list(object.DescendantFonts)[0]) || {};
      font.fallback = this.get(child.DW) ?? 1000;
      const table = list(child.W); // "first [w w w]" or "first last w"
      for (let i = 0; i < table.length;) {
        if (Array.isArray(table[i + 1])) { table[i + 1].forEach((w, n) => font.widths.set(table[i] + n, this.get(w))); i += 2; }
        else { for (let code = table[i]; code <= Math.min(table[i + 1], table[i] + 65535); code++) font.widths.set(code, table[i + 2]); i += 3; }
      }
    } else list(object.Widths).forEach((w, n) => font.widths.set((this.get(object.FirstChar) || 0) + n, w));
    object.__map = font;
    return font;
  }
  /// Width of a string in thousandths of the font size.
  measure(bytes, font) {
    let sum = 0;
    const size = font ? font.width : 1;
    for (let i = 0; i + size <= bytes.length; i += size) sum += (font && font.widths.get(size === 2 ? bytes[i] * 256 + bytes[i + 1] : bytes[i])) ?? (font ? font.fallback : 500);
    return sum;
  }
  cmap(data) {
    const map = new Map();
    const number = (bytes) => bytes.reduce((sum, b) => sum * 256 + b, 0);
    const unicode = (bytes) => new TextDecoder("utf-16be").decode(bytes);
    const parser = new PdfParser(data);
    let args = [];
    for (let value; (value = parser.next()) !== undefined;) {
      if (!(value instanceof PdfOp)) { args.push(value); continue; }
      if (value.op === "endbfchar") {
        for (let i = 0; i + 1 < args.length; i += 2) map.set(number(args[i]), unicode(args[i + 1]));
      } else if (value.op === "endbfrange") {
        for (let i = 0; i + 2 < args.length; i += 3) {
          const low = number(args[i]), high = Math.min(number(args[i + 1]), low + 65535), target = args[i + 2];
          for (let code = low; code <= high; code++) {
            if (Array.isArray(target)) { if (target[code - low]) map.set(code, unicode(target[code - low])); continue; }
            const bytes = Uint8Array.from(target);
            const last = bytes.length - 1;
            const sum = (bytes[last - 1] || 0) * 256 + bytes[last] + code - low;
            if (last > 0) bytes[last - 1] = sum >> 8;
            bytes[last] = sum & 255;
            map.set(code, unicode(bytes));
          }
        }
      }
      args = [];
    }
    return map;
  }
  decode(bytes, font) {
    if (!font || !font.map) return font && font.width === 2 ? "" : new TextDecoder("windows-1252").decode(bytes);
    let out = "";
    for (let i = 0; i + font.width <= bytes.length; i += font.width) {
      const code = font.width === 2 ? bytes[i] * 256 + bytes[i + 1] : bytes[i];
      out += font.map.get(code) ?? (font.width === 1 ? String.fromCharCode(code) : "");
    }
    return out;
  }
  async content(data, resources, depth = 0) {
    const fonts = this.get((resources || {}).Font) || {};
    const forms = this.get((resources || {}).XObject) || {};
    const parser = new PdfParser(data);
    let args = [], font = null, size = 1, out = "", lineY = null, x = 0, y = 0, scaleX = 1, scaleY = 1;
    let pen = 0; // where the last glyph ended, to tell a word gap from kerning
    const lineBreak = () => { if (out && !out.endsWith("\n")) out += "\n"; };
    const moved = () => {
      const em = Math.abs(size * scaleX) || 1;
      if (lineY !== null && Math.abs(y - lineY) > em * 0.3) lineBreak();
      else if (out && !/\s$/.test(out) && (x - pen > em * 0.15 || x < pen - em)) out += " ";
      lineY = y;
      pen = x;
    };
    const show = (bytes) => { out += this.decode(bytes, font); pen += this.measure(bytes, font) / 1000 * size * scaleX; };
    for (let value; (value = parser.next()) !== undefined;) {
      if (!(value instanceof PdfOp)) { args.push(value); if (args.length > 200) args.shift(); continue; }
      const a = args;
      args = [];
      switch (value.op) {
        case "BT": x = y = 0; scaleX = scaleY = 1; break;
        case "Tf": font = a[0] instanceof PdfName ? await this.font(this.get(fonts[a[0].name])) : null; size = Number(a[1]) || 1; break;
        case "Tj": if (a[0] instanceof Uint8Array) show(a[0]); break;
        case "'": case '"': lineBreak(); if (a[a.length - 1] instanceof Uint8Array) show(a[a.length - 1]); break;
        case "TJ":
          for (const part of Array.isArray(a[0]) ? a[0] : []) {
            if (part instanceof Uint8Array) show(part);
            else if (typeof part === "number") { if (part < -180 && !/\s$/.test(out)) out += " "; pen -= part / 1000 * size * scaleX; }
          }
          break;
        case "Td": case "TD": x += (a[0] || 0) * scaleX; y += (a[1] || 0) * scaleY; moved(); break;
        case "Tm": scaleX = a[0] || 1; scaleY = a[3] || 1; x = a[4] || 0; y = a[5] || 0; moved(); break;
        case "T*": lineBreak(); break;
        case "BI": { // inline picture: jump past its data
          while (parser.i < parser.end && !(parser.b[parser.i] === 69 && parser.b[parser.i + 1] === 73 && pdfSpace(parser.b[parser.i - 1]) && (parser.i + 2 >= parser.end || pdfSpace(parser.b[parser.i + 2])))) parser.i++;
          parser.i += 2;
          break;
        }
        case "Do": {
          const form = a[0] instanceof PdfName ? this.get(forms[a[0].name]) : null;
          if (depth < 6 && form && form.Subtype instanceof PdfName && form.Subtype.name === "Form") {
            const inner = await this.stream(form).catch(() => null);
            if (inner) { lineBreak(); out += await this.content(inner, this.get(form.Resources) || resources, depth + 1); }
          }
          break;
        }
      }
    }
    return out;
  }
}

async function readPdf(file) {
  if (file.size > MAX_PDF_FILE) throw new Error(`${file.name} is larger than 40 MB.`);
  const pdf = await new PdfDocument(new Uint8Array(await file.arrayBuffer())).open();
  const pages = pdf.pages().slice(0, 300);
  let out = "";
  let found = false;
  for (let i = 0; i < pages.length && out.length < 400000; i++) {
    const parts = [];
    for (const ref of [pdf.get(pages[i].node.Contents)].flat()) {
      const object = pdf.get(ref);
      if (object && object.__start) { const data = await pdf.stream(object).catch(() => null); if (data) parts.push(data, Uint8Array.of(10)); }
    }
    const data = new Uint8Array(await new Blob(parts).arrayBuffer());
    const text = (await pdf.content(data, pages[i].resources)).replace(/[ \t]+/g, " ").replace(/ ?\n ?/g, "\n").replace(/\n{3,}/g, "\n\n").trim();
    if (text) found = true;
    out += `${out ? "\n\n" : ""}--- Page ${i + 1} ---\n${text}`;
  }
  if (!found) throw new Error(`${file.name} has no readable text (it may be a scan). Attach a picture of the page to a vision model instead.`);
  return out;
}
