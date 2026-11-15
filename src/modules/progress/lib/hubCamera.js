import { Capacitor, registerPlugin } from '@capacitor/core';

/**
 * Bridge to HubCameraPlugin (android/app/src/main/java/sg/akk/hub). In the Android
 * app the live picture is drawn by CameraX behind the WebView — the full sensor,
 * so 1× matches the phone's own camera — and the page keeps the frame transparent.
 * WebView getUserMedia handed back a cropped feed that looked ~2× zoomed in.
 */
const HubCamera = registerPlugin('HubCamera');

/** True only inside an Android build that ships the plugin (older APKs fall back to getUserMedia). */
export function hubCameraAvailable() {
  try {
    return Capacitor.getPlatform() === 'android' && Capacitor.isPluginAvailable('HubCamera');
  } catch {
    return false;
  }
}

/** Viewport rect (CSS px) of an element, in the shape the plugin expects. */
export function rectOf(el) {
  const r = el?.getBoundingClientRect?.();
  if (!r) return { x: 0, y: 0, width: 1, height: 1 };
  return { x: r.left, y: r.top, width: Math.max(1, r.width), height: Math.max(1, r.height) };
}

/** Opens the camera behind the WebView at `rect`. Resolves { facing, zoom, zoomMin, zoomMax, hasFlash }. */
export async function hubCameraStart({ facing = 'back', zoom = 1, rect } = {}) {
  const info = await HubCamera.start({ facing, zoom, ...(rect || {}) });
  const zoomMin = Number(info?.zoomMin) || 1;
  const zoomMax = Number(info?.zoomMax) || 1;
  return {
    facing: info?.facing === 'front' ? 'front' : 'back',
    zoomMin,
    zoomMax: Math.max(zoomMin, zoomMax),
    zoom: Number(info?.zoom) || 1,
    hasFlash: Boolean(info?.hasFlash),
  };
}

export async function hubCameraStop() {
  try {
    await HubCamera.stop();
  } catch {
    /* already stopped */
  }
}

export function hubCameraSetRect(rect) {
  return HubCamera.setRect(rect).catch(() => {});
}

export function hubCameraSetZoom(ratio) {
  return HubCamera.setZoom({ ratio }).catch(() => {});
}

/** True if the light actually switched. */
export async function hubCameraSetTorch(on) {
  try {
    await HubCamera.setTorch({ on: Boolean(on) });
    return true;
  } catch {
    return false;
  }
}

/** Full-field still from the camera hardware, upright, as a JPEG blob. */
export async function hubCameraCaptureBlob() {
  const { path } = await HubCamera.capture();
  if (!path) throw new Error('Camera returned no photo');
  const res = await fetch(Capacitor.convertFileSrc(`file://${path}`));
  if (!res.ok) throw new Error(`Could not read the photo (${res.status})`);
  return res.blob();
}
