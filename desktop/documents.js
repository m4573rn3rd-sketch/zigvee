// Shrinks attached pictures in the window. Text, PDF and Word files are read by Zigvee itself (DocumentText.swift).
"use strict";

/// Pictures are resized to at most 1600 px and sent as JPEG, which every provider accepts.
async function readPicture(file, asJPEG = false) {
  const bitmap = await createImageBitmap(file).catch(() => { throw new Error(`${file.name} could not be opened as a picture.`); });
  const scale = Math.min(1, 1600 / Math.max(bitmap.width, bitmap.height));
  if (!asJPEG && scale === 1 && file.size < 1500000 && /^image\/(png|jpeg)$/.test(file.type)) {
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
