// The hero's 3D figure: the grey System Data block from Storage settings,
// pulled apart into the layers it is made of. It tells the same story as the
// storage bar below it, with the same parts, sizes, colours and timing, so
// the two read as one figure. Decorative: the bar and its list carry the
// data for everyone else.
//
// Built into docs/hero-scene.js by scripts/build-site.sh.

import {
  CanvasTexture, Color, DirectionalLight, Group, HemisphereLight, Mesh, MeshBasicMaterial,
  MeshStandardMaterial, PerspectiveCamera, PlaneGeometry, Raycaster, SRGBColorSpace, Scene,
  Vector2, WebGLRenderer,
} from "three";
import { RoundedBoxGeometry } from "three/addons/geometries/RoundedBoxGeometry.js";

// The same parts as the storage bar, in the same order, top to bottom.
const PARTS = [
  { gb: 23.8, color: "--review" },
  { gb: 19.5, color: "--review" },
  { gb: 15.9, color: "--review" },
  { gb: 13.3, color: "--manual" },
  { gb: 8.1, color: "--review" },
  { gb: 6.6, color: "--safe" },
  { gb: 20.7, color: "--mystery" },
];

const SIDE = 1.7;
const HEIGHT = 2.2;
const GAP = 0.14;
const FAN = 0.09; // radians between neighbouring layers once unpacked
// The bar below starts unpacking at 0.9 s, one part every 0.09 s.
const START_MS = 900;
const STEP_MS = 90;
const UNPACK_MS = 900;

// Screen-right as seen from the camera, so a drawer slides out beside the
// stack rather than over the layer below it.
const DRAWER = { x: 0.8 * 0.42, z: -0.6 * 0.42 };

const easeOut = (t) => 1 - Math.pow(1 - t, 3);
const clamp01 = (t) => Math.min(Math.max(t, 0), 1);

export function mount(container) {
  const reduceMotion = matchMedia("(prefers-reduced-motion: reduce)");
  // The figure unpacks with the bar below when it arrives in time. Loaded
  // later than that, it unpacks on arrival instead of appearing already open.
  const start = Math.max(START_MS, performance.now() + 300);
  const darkScheme = matchMedia("(prefers-color-scheme: dark)");

  const renderer = new WebGLRenderer({ antialias: true, alpha: true, powerPreference: "low-power" });
  renderer.outputColorSpace = SRGBColorSpace;
  renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
  renderer.domElement.setAttribute("aria-hidden", "true");
  container.append(renderer.domElement);

  const scene = new Scene();
  const camera = new PerspectiveCamera(30, 1, 0.1, 50);
  camera.position.set(4.6, 3.1, 6.2);
  camera.lookAt(0, -0.05, 0);

  const sky = new HemisphereLight(0xffffff, 0x8a9099, 1.6);
  const key = new DirectionalLight(0xffffff, 1.9);
  key.position.set(-3, 6, 4);
  const rim = new DirectionalLight(0xffffff, 0.6);
  rim.position.set(4, 2, -5);
  scene.add(sky, key, rim);

  // A soft contact shadow, drawn once: cheaper than a shadow map and it
  // never shows the aliasing a small shadow map would.
  const shadowCanvas = document.createElement("canvas");
  shadowCanvas.width = shadowCanvas.height = 128;
  const ctx = shadowCanvas.getContext("2d");
  const glow = ctx.createRadialGradient(64, 64, 4, 64, 64, 64);
  glow.addColorStop(0, "rgba(0,0,0,0.32)");
  glow.addColorStop(1, "rgba(0,0,0,0)");
  ctx.fillStyle = glow;
  ctx.fillRect(0, 0, 128, 128);
  const shadow = new Mesh(
    new PlaneGeometry(3.6, 3.6),
    new MeshBasicMaterial({ map: new CanvasTexture(shadowCanvas), transparent: true, depthWrite: false }),
  );
  shadow.rotation.x = -Math.PI / 2;
  shadow.position.y = -HEIGHT / 2 - 0.42;
  scene.add(shadow);

  const figure = new Group();
  scene.add(figure);

  const total = PARTS.reduce((sum, part) => sum + part.gb, 0);
  const middle = (PARTS.length - 1) / 2;
  let top = HEIGHT / 2;
  const layers = PARTS.map((part, i) => {
    const thickness = (part.gb / total) * HEIGHT;
    const geometry = new RoundedBoxGeometry(SIDE, thickness - 0.004, SIDE, 3, Math.min(0.05, thickness / 3));
    const material = new MeshStandardMaterial({ roughness: 0.5, metalness: 0 });
    const mesh = new Mesh(geometry, material);
    mesh.userData.index = i;
    figure.add(mesh);
    const packedY = top - thickness / 2;
    top -= thickness;
    return {
      mesh, material, packedY,
      unpackedY: packedY + (middle - i) * GAP,
      yaw: (i - middle) * FAN,
      grey: new Color(), color: new Color(),
      lift: 0,
    };
  });

  function readColors() {
    const style = getComputedStyle(document.documentElement);
    const css = (name) => style.getPropertyValue(name).trim();
    layers.forEach((layer, i) => {
      layer.grey.set(css("--mystery"));
      layer.color.set(css(PARTS[i].color));
    });
    sky.groundColor.set(darkScheme.matches ? 0x2a2e33 : 0x8a9099);
    sky.intensity = darkScheme.matches ? 1.1 : 1.6;
  }
  readColors();

  // Hovering a layer lifts it and marks its row in the list, and the other
  // way round, so the figure points at the data instead of standing in for it.
  const rows = [...document.querySelectorAll(".parts li")];
  let hovered = -1;
  function setHovered(index) {
    if (index === hovered) return;
    hovered = index;
    rows.forEach((row, i) => row.classList.toggle("lit", i === index));
    container.style.cursor = index >= 0 ? "pointer" : "";
    wake();
  }
  rows.forEach((row, i) => {
    row.addEventListener("pointerenter", () => setHovered(i));
    row.addEventListener("pointerleave", () => setHovered(-1));
  });

  const raycaster = new Raycaster();
  const pointer = new Vector2();
  const tilt = { x: 0, y: 0, targetX: 0, targetY: 0 };
  container.addEventListener("pointermove", (event) => {
    const box = container.getBoundingClientRect();
    pointer.set(
      ((event.clientX - box.left) / box.width) * 2 - 1,
      -((event.clientY - box.top) / box.height) * 2 + 1,
    );
    tilt.targetX = pointer.x;
    tilt.targetY = pointer.y;
    raycaster.setFromCamera(pointer, camera);
    const hit = raycaster.intersectObjects(figure.children)[0];
    setHovered(hit ? hit.object.userData.index : -1);
  });
  container.addEventListener("pointerleave", () => {
    tilt.targetX = tilt.targetY = 0;
    setHovered(-1);
  });
  // Clicking a layer takes the reader to its row.
  container.addEventListener("click", () => {
    if (hovered >= 0) rows[hovered]?.scrollIntoView({ behavior: reduceMotion.matches ? "auto" : "smooth", block: "center" });
  });

  function resize() {
    const { width, height } = container.getBoundingClientRect();
    if (!width || !height) return;
    renderer.setSize(width, height, false);
    camera.aspect = width / height;
    camera.updateProjectionMatrix();
    wake();
  }
  new ResizeObserver(resize).observe(container);

  // Render only while something moves and the figure is on screen.
  let visible = true;
  let frame = 0;
  let last = performance.now();
  function wake() {
    if (!frame && visible && !document.hidden) {
      last = performance.now();
      frame = requestAnimationFrame(tick);
    }
  }
  new IntersectionObserver(([entry]) => {
    visible = entry.isIntersecting;
    if (visible) wake();
  }).observe(container);
  document.addEventListener("visibilitychange", () => { if (!document.hidden) wake(); });
  darkScheme.addEventListener("change", () => { readColors(); wake(); });
  reduceMotion.addEventListener("change", wake);

  function tick(now) {
    frame = 0;
    const dt = Math.min((now - last) / 1000, 0.05);
    last = now;
    const still = reduceMotion.matches;
    const follow = still ? 1 : 1 - Math.exp(-dt * 6);
    let moving = false;

    layers.forEach((layer, i) => {
      const target = still ? 1 : clamp01((now - start - i * STEP_MS) / UNPACK_MS);
      if (target < 1) moving = true;
      const p = easeOut(target);
      const liftTarget = i === hovered ? 1 : 0;
      layer.lift += (liftTarget - layer.lift) * follow;
      if (Math.abs(liftTarget - layer.lift) > 0.002) moving = true;

      const mesh = layer.mesh;
      mesh.position.y = layer.packedY + (layer.unpackedY - layer.packedY) * p;
      mesh.rotation.y = layer.yaw * p;
      // A hovered layer slides out sideways like a drawer. Towards the reader
      // it would cover the thin layer under it.
      mesh.position.x = layer.lift * DRAWER.x;
      mesh.position.z = layer.lift * DRAWER.z;
      layer.material.color.copy(layer.grey).lerp(layer.color, p);
      layer.material.emissive.copy(layer.color).multiplyScalar(layer.lift * 0.12);
    });

    tilt.x += (tilt.targetX - tilt.x) * follow;
    tilt.y += (tilt.targetY - tilt.y) * follow;
    if (Math.abs(tilt.targetX - tilt.x) + Math.abs(tilt.targetY - tilt.y) > 0.002) moving = true;
    const sway = still ? 0 : Math.sin(now / 2600) * 0.12;
    figure.rotation.y = sway + tilt.x * 0.28;
    figure.rotation.x = -tilt.y * 0.1;
    figure.position.y = still ? 0 : Math.sin(now / 1900) * 0.04;
    if (!still) moving = true; // the idle sway never stops

    renderer.render(scene, camera);
    if (moving && visible && !document.hidden) frame = requestAnimationFrame(tick);
  }

  resize();
  wake();
  container.classList.add("ready");
}
