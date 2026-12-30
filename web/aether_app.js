const BUTTON_ACTIONS = {
  pause: "ui_pause",
  inventory: "inventory_toggle",
  break: "break",
  place: "place",
  jump: "jump",
  descend: "sneak",
};

const STICK_DEADZONE = 0.15;
const LOOK_BASE_SPEED = 2.2;
const LOOK_REF_MIN_DIM = 400;

function assetUrl(relPath) {
  return new URL(relPath, import.meta.url).href;
}

export function hostImports({ canvas, input, onCursorMode, onInputMode, onReady }) {
  let wasmExports = null;
  onReady((exports) => {
    wasmExports = exports;
  });

  const stylesheet = document.createElement("link");
  stylesheet.rel = "stylesheet";
  stylesheet.href = assetUrl("./touch/touch.css");
  document.head.append(stylesheet);

  const overlay = document.createElement("div");
  overlay.id = "touch";
  overlay.hidden = true;

  const addIcon = (file) => {
    const img = document.createElement("img");
    img.src = assetUrl(`./touch/${file}`);
    img.alt = img.id = file.split(".")[0];
    img.draggable = false;
    overlay.append(img);
    return img;
  };

  const ring = addIcon("ring.svg");
  const knob = addIcon("knob.svg");
  const buttonElements = new Map();
  for (const name of Object.keys(BUTTON_ACTIONS)) {
    buttonElements.set(name, addIcon(`${name}.png`));
  }
  document.body.append(overlay);

  const fingers = new Map();
  const actionCounts = new Map();
  let stickPointerId = null;
  let cursorMode = "visible";
  let inputMode = "keyboard_mouse";

  const setActionPressed = (action, element, down) => {
    const prev = actionCounts.get(action) || 0;
    const next = down ? prev + 1 : Math.max(0, prev - 1);
    if (next === 0) actionCounts.delete(action);
    else actionCounts.set(action, next);
    if (element) element.classList.toggle("pressed", next > 0);
    if ((prev > 0) !== (next > 0)) {
      input.setActionButton(action, next > 0);
    }
  };

  const resetStick = () => {
    stickPointerId = null;
    knob.style.translate = "0px 0px";
    input.setActionVector2("move", 0, 0);
  };

  const updateStick = (clientX, clientY) => {
    const ringRect = ring.getBoundingClientRect();
    const knobRect = knob.getBoundingClientRect();
    const halfW = ringRect.width * 0.5;
    const halfH = ringRect.height * 0.5;
    if (halfW <= 0 || halfH <= 0) return;

    const nx = (clientX - (ringRect.left + halfW)) / halfW;
    const ny = (clientY - (ringRect.top + halfH)) / halfH;
    const len = Math.hypot(nx, ny);
    const clampedLen = Math.min(1, len);
    const dirX = len > 0 ? nx / len : 0;
    const dirY = len > 0 ? ny / len : 0;

    const maxTravel = Math.max(0, (ringRect.width - knobRect.width) * 0.5);
    knob.style.translate = `${dirX * clampedLen * maxTravel}px ${dirY * clampedLen * maxTravel}px`;

    if (clampedLen <= STICK_DEADZONE) {
      input.setActionVector2("move", 0, 0);
      return;
    }
    const mag = (clampedLen - STICK_DEADZONE) / (1 - STICK_DEADZONE);
    // Forward is +Y in gameplay bindings; screen Y increases downward.
    input.setActionVector2("move", dirX * mag, -dirY * mag);
  };

  const canvasPoint = (clientX, clientY) => {
    const rect = canvas.getBoundingClientRect();
    if (rect.width <= 0 || rect.height <= 0) return null;
    return {
      x: ((clientX - rect.left) * canvas.width) / rect.width,
      y: ((clientY - rect.top) * canvas.height) / rect.height,
    };
  };

  const hotbarSlotAt = (clientX, clientY) => {
    if (!wasmExports || typeof wasmExports.crosscraft_hotbar_slot_at !== "function") {
      return -1;
    }
    const pt = canvasPoint(clientX, clientY);
    if (!pt) return -1;
    return wasmExports.crosscraft_hotbar_slot_at(pt.x, pt.y);
  };

  const releasePointer = (pointerId) => {
    const finger = fingers.get(pointerId);
    if (!finger) return;
    fingers.delete(pointerId);
    if (finger.kind === "stick") {
      if (stickPointerId === pointerId) resetStick();
    } else if (finger.action) {
      setActionPressed(finger.action, finger.element, false);
    }
  };

  const releaseAll = () => {
    fingers.clear();
    actionCounts.clear();
    for (const el of buttonElements.values()) el.classList.remove("pressed");
    resetStick();
    input.clearVirtualActions();
  };

  const syncVisibility = () => {
    const show = cursorMode === "captured" && inputMode === "touch";
    if (overlay.hidden === !show) return;
    overlay.hidden = !show;
    if (!show) releaseAll();
  };

  overlay.addEventListener("pointerdown", (e) => {
    if (e.pointerType !== "touch") return;
    e.preventDefault();
    input.notifyTouchActivity();
    try {
      overlay.setPointerCapture(e.pointerId);
    } catch {}

    const target = e.target;
    if (target === ring) {
      if (stickPointerId !== null) return;
      stickPointerId = e.pointerId;
      fingers.set(e.pointerId, { kind: "stick", x: e.clientX, y: e.clientY });
      updateStick(e.clientX, e.clientY);
      return;
    }

    const buttonAction = target && target.id ? BUTTON_ACTIONS[target.id] : undefined;
    if (buttonAction) {
      fingers.set(e.pointerId, {
        kind: "button",
        action: buttonAction,
        element: target,
        x: e.clientX,
        y: e.clientY,
      });
      setActionPressed(buttonAction, target, true);
      return;
    }

    const slot = hotbarSlotAt(e.clientX, e.clientY);
    if (slot >= 0) {
      const slotAction = `hotbar_slot_${slot + 1}`;
      fingers.set(e.pointerId, {
        kind: "hotbar",
        action: slotAction,
        element: null,
        x: e.clientX,
        y: e.clientY,
      });
      setActionPressed(slotAction, null, true);
      return;
    }

    fingers.set(e.pointerId, {
      kind: "look",
      action: null,
      element: null,
      x: e.clientX,
      y: e.clientY,
    });
  });

  overlay.addEventListener("pointermove", (e) => {
    const finger = fingers.get(e.pointerId);
    if (!finger) return;
    e.preventDefault();
    if (finger.kind === "stick") {
      if (stickPointerId === e.pointerId) updateStick(e.clientX, e.clientY);
    } else if (finger.kind === "look") {
      const minDim = Math.max(240, Math.min(window.innerWidth, window.innerHeight));
      const lookScale = LOOK_BASE_SPEED * (LOOK_REF_MIN_DIM / minDim);
      const dx = (e.clientX - finger.x) * lookScale;
      const dy = (e.clientY - finger.y) * lookScale;
      if (dx !== 0 || dy !== 0) {
        input.addActionVector2("look", dx, dy);
      }
    }
    finger.x = e.clientX;
    finger.y = e.clientY;
  });

  const onPointerEnd = (e) => releasePointer(e.pointerId);
  overlay.addEventListener("pointerup", onPointerEnd);
  overlay.addEventListener("pointercancel", onPointerEnd);
  overlay.addEventListener("lostpointercapture", onPointerEnd);
  overlay.addEventListener("contextmenu", (e) => e.preventDefault());

  window.addEventListener("blur", releaseAll);
  document.addEventListener("visibilitychange", () => {
    if (document.hidden) releaseAll();
  });

  onCursorMode((mode) => {
    cursorMode = mode;
    syncVisibility();
  });
  onInputMode((mode) => {
    inputMode = mode;
    syncVisibility();
  });

  return {};
}
