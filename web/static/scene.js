// The room: ThinkPad in the middle, a PC on each side. Purely a status display:
// a machine lights up in the colour of the OS it runs, and packets travel the
// cable while the controller talks to it. All controls live in the page below.
import * as THREE from './vendor/three.module.min.js';

const css = getComputedStyle(document.documentElement);
const cssColor = name => new THREE.Color(css.getPropertyValue(name).trim());
const INK = cssColor('--ink'), CABLE = cssColor('--line');
const GLOW = {
  WINDOWS: cssColor('--windows'), UBUNTU: cssColor('--ubuntu'), KALI: cssColor('--kali'),
  UNKNOWN: cssColor('--warn'), TRANSITIONING: cssColor('--paper'),
};
// How brightly a machine glows in each state (TRANSITIONING pulses instead).
const LEVEL = { WINDOWS: 1, UBUNTU: 1, KALI: 1, UNKNOWN: 0.3, OFF: 0 };

const box = (w, h, d, material) => new THREE.Mesh(new THREE.BoxGeometry(w, h, d), material);
const at = (mesh, x, y, z) => { mesh.position.set(x, y, z); return mesh; };

// ---------- what the monitors show ----------
function texture(draw) {
  const canvas = document.createElement('canvas');
  canvas.width = 288; canvas.height = 160;
  const g = canvas.getContext('2d');
  draw(g, canvas.width, canvas.height);
  const map = new THREE.CanvasTexture(canvas);
  map.colorSpace = THREE.SRGBColorSpace;
  return map;
}
function backdrop(g, w, h, from, to) {
  const fill = g.createLinearGradient(0, 0, w, h);
  fill.addColorStop(0, from); fill.addColorStop(1, to);
  g.fillStyle = fill; g.fillRect(0, 0, w, h);
  g.fillStyle = g.strokeStyle = '#fff';
}
const SCREENS = {
  WINDOWS: texture((g, w, h) => {
    backdrop(g, w, h, '#0b3d86', '#3d9bf0');
    for (const [x, y] of [[-1, -1], [0, -1], [-1, 0], [0, 0]]) g.fillRect(w / 2 + x * 36 + 2, h / 2 + y * 36 + 2, 32, 32);
  }),
  UBUNTU: texture((g, w, h) => {
    backdrop(g, w, h, '#8a2c10', '#ff7a45');
    g.lineWidth = 11; g.beginPath(); g.arc(w / 2, h / 2, 30, 0, Math.PI * 2); g.stroke();
    for (const turn of [-90, 30, 150]) {
      const a = turn * Math.PI / 180;
      g.fillStyle = '#ff7a45'; g.beginPath(); g.arc(w / 2 + Math.cos(a) * 31, h / 2 + Math.sin(a) * 31, 16, 0, Math.PI * 2); g.fill();
      g.fillStyle = '#fff'; g.beginPath(); g.arc(w / 2 + Math.cos(a) * 44, h / 2 + Math.sin(a) * 44, 10, 0, Math.PI * 2); g.fill();
    }
  }),
  KALI: texture((g, w, h) => {
    backdrop(g, w, h, '#150d3a', '#4a35a8');
    g.lineWidth = 13; g.lineCap = g.lineJoin = 'round';
    g.beginPath(); g.moveTo(w / 2 - 52, h / 2 - 34); g.lineTo(w / 2 - 14, h / 2); g.lineTo(w / 2 - 52, h / 2 + 34); g.stroke();
    g.beginPath(); g.moveTo(w / 2 + 4, h / 2 + 36); g.lineTo(w / 2 + 56, h / 2 + 36); g.stroke();
  }),
  UNKNOWN: texture((g, w, h) => {
    backdrop(g, w, h, '#2a220c', '#5a4812');
    g.font = '700 96px system-ui, sans-serif'; g.textAlign = 'center'; g.textBaseline = 'middle';
    g.fillStyle = '#ffc857'; g.fillText('?', w / 2, h / 2 + 6);
  }),
  TRANSITIONING: texture((g, w, h) => {
    backdrop(g, w, h, '#1b2146', '#2c3570');
    for (const x of [-44, 0, 44]) { g.beginPath(); g.arc(w / 2 + x, h / 2, 11, 0, Math.PI * 2); g.fill(); }
  }),
  THINKPAD: texture((g, w, h) => {
    backdrop(g, w, h, '#161c3c', '#27306a');
    g.globalAlpha = 0.85;
    [70, 120, 92, 140, 104].forEach((length, row) => g.fillRect(40, 30 + row * 22, length, 9));
  }),
};
SCREENS.OFF = SCREENS.TRANSITIONING;  // Never visible: an off screen is black.

// ---------- the machines ----------
const metal = (color, roughness = 0.5) => new THREE.MeshStandardMaterial({ color, roughness, metalness: 0.4 });
const CASE = metal(0x414b8c), CASE_DARK = metal(0x262d58, 0.4), SHELF = metal(0x2a3162, 0.8);
const GLASS = new THREE.MeshStandardMaterial({ color: 0x080a16, roughness: 0.15, metalness: 0.6 });
const lamp = () => new THREE.MeshStandardMaterial({ color: 0x05060c, emissive: 0xffffff, emissiveIntensity: 0 });
const display = () => new THREE.MeshBasicMaterial({ map: SCREENS.OFF, color: 0x000000, toneMapped: false });

function fan(material) {
  const group = new THREE.Group();
  const blades = new THREE.Group();
  for (let i = 0; i < 3; i++) {
    const blade = box(0.42, 0.07, 0.012, material);
    blade.rotation.z = i * Math.PI / 3;
    blades.add(blade);
  }
  group.add(new THREE.Mesh(new THREE.TorusGeometry(0.25, 0.03, 8, 40), material), blades);
  group.rotation.y = Math.PI / 2;
  group.userData.blades = blades;
  return group;
}

// A tower with a light strip in front and two fans behind a glass side that faces `side` (±1 on x).
function tower(light, side) {
  const group = new THREE.Group();
  const fans = [at(fan(light), 0.445 * side, 1.38, -0.05), at(fan(light), 0.445 * side, 0.7, -0.05)];
  group.add(
    at(box(0.86, 1.8, 1.7, CASE), 0, 0.96, 0),
    at(box(0.74, 1.62, 0.02, GLASS), 0, 0.96, 0.855),
    at(box(0.045, 1.3, 0.02, light), -0.24 * side, 0.96, 0.87),
    at(box(0.02, 1.56, 1.46, GLASS), 0.432 * side, 0.98, -0.02),
    at(box(0.7, 0.06, 1.5, CASE_DARK), 0, 0.03, 0), ...fans);
  group.userData.fans = fans.map(f => f.userData.blades);
  return group;
}

function monitor(screen) {
  const group = new THREE.Group();
  group.add(
    at(box(0.62, 0.04, 0.36, CASE_DARK), 0, 0.02, 0),
    at(box(0.07, 0.5, 0.06, CASE_DARK), 0, 0.28, -0.04),
    at(box(1.86, 1.1, 0.05, CASE_DARK), 0, 1.02, 0),
    at(new THREE.Mesh(new THREE.PlaneGeometry(1.76, 1.0), screen), 0, 1.02, 0.027));
  return group;
}

function laptop(screen) {
  const group = new THREE.Group();
  const lid = new THREE.Group();
  lid.add(at(box(1.5, 0.96, 0.04, CASE_DARK), 0, 0.48, 0),
          at(new THREE.Mesh(new THREE.PlaneGeometry(1.4, 0.86), screen), 0, 0.49, 0.022));
  at(lid, 0, 0.07, -0.5).rotation.x = -0.3;
  const trackpoint = new THREE.Mesh(new THREE.SphereGeometry(0.028, 12, 8), new THREE.MeshBasicMaterial({ color: 0xff3b30 }));
  group.add(at(box(1.5, 0.07, 1.04, CASE_DARK), 0, 0.035, 0),
            at(box(1.3, 0.004, 0.5, GLASS), 0, 0.072, -0.14), at(trackpoint, 0, 0.085, -0.02), lid);
  return group;
}

function glowTexture() {
  return texture((g, w, h) => {
    const fill = g.createRadialGradient(w / 2, h / 2, 0, w / 2, h / 2, h / 2);
    fill.addColorStop(0, 'rgba(255,255,255,0.9)'); fill.addColorStop(0.45, 'rgba(255,255,255,0.22)'); fill.addColorStop(1, 'rgba(255,255,255,0)');
    g.clearRect(0, 0, w, h); g.fillStyle = fill; g.fillRect(0, 0, w, h);
  });
}

export function createScene(stage, onPick) {
  const canvas = stage.querySelector('canvas');
  const renderer = new THREE.WebGLRenderer({ canvas, antialias: true, alpha: true, powerPreference: 'low-power' });
  const scene = new THREE.Scene();
  scene.fog = new THREE.Fog(INK, 13, 34);
  const camera = new THREE.PerspectiveCamera(30, 2, 0.1, 80);
  const still = matchMedia('(prefers-reduced-motion: reduce)').matches;

  const floor = new THREE.Mesh(new THREE.CircleGeometry(40, 48), new THREE.MeshStandardMaterial({ color: 0x181d3a, roughness: 0.9 }));
  floor.rotation.x = -Math.PI / 2;
  const grid = new THREE.GridHelper(60, 60, 0x262d58, 0x1e244a);
  grid.position.y = 0.002;
  const sun = new THREE.DirectionalLight(0xffffff, 1.7);
  sun.position.set(-5, 9, 7);
  scene.add(floor, grid, sun, new THREE.HemisphereLight(0xb4bdff, 0x10132a, 1.7));

  // ThinkPad: always on, on its shelf in the middle.
  const hub = new THREE.Group();
  hub.add(at(box(2.1, 0.5, 1.5, SHELF), 0, 0.25, 0),
          at(laptop(new THREE.MeshBasicMaterial({ map: SCREENS.THINKPAD, toneMapped: false })), 0, 0.5, 0.05));
  hub.position.set(0, 0, -0.6);
  scene.add(hub);

  const glow = glowTexture();
  const tags = Object.fromEntries([...stage.querySelectorAll('.tag')].map(tag => [tag.dataset.tag, tag]));
  const anchors = { thinkpad: new THREE.Vector3(0, 2.0, -0.6) };
  const hitboxes = [];

  // One PC: tower + monitor, a pool of light on the floor, and a cable to the ThinkPad.
  function pc(name, side, scale) {
    const light = lamp(), screen = display();
    const group = new THREE.Group();
    const body = tower(light, side);
    at(body, 1.0 * side, 0, 0).rotation.y = -0.5 * side;
    body.scale.setScalar(scale);
    const view = monitor(screen);
    at(view, -0.75 * side, 0, 0.25).rotation.y = -0.16 * side;
    const pool = new THREE.Mesh(new THREE.PlaneGeometry(7.5, 7.5), new THREE.MeshBasicMaterial({
      map: glow, transparent: true, opacity: 0, depthWrite: false, blending: THREE.AdditiveBlending }));
    at(pool, 0, 0.012, 0.2).rotation.x = -Math.PI / 2;
    const bulb = new THREE.PointLight(0xffffff, 0, 9, 1.6);
    bulb.position.set(-0.2 * side, 1.5, 1.6);
    group.add(body, view, pool, bulb);
    group.position.set(3.5 * side, 0, 0);
    scene.add(group);

    const path = new THREE.QuadraticBezierCurve3(
      new THREE.Vector3(1.05 * side, 0.03, -0.4), new THREE.Vector3(2.4 * side, 0.03, 1.5), new THREE.Vector3(4.2 * side, 0.03, 0.75));
    const cable = new THREE.Mesh(new THREE.TubeGeometry(path, 40, 0.014, 6), new THREE.MeshBasicMaterial({ color: 0x343d75 }));
    const packets = [0, 1, 2].map(() => new THREE.Mesh(new THREE.SphereGeometry(0.05, 12, 8), new THREE.MeshBasicMaterial({ toneMapped: false })));
    scene.add(cable, ...packets);

    const hit = at(box(4.2, 2.3, 2.2, new THREE.MeshBasicMaterial()), 3.5 * side, 1.15, 0.1);
    hit.visible = false; hit.userData.name = name;
    scene.add(hit); hitboxes.push(hit);
    anchors[name] = new THREE.Vector3(3.5 * side, 2.2, 0);
    return { state: 'OFF', level: 0, color: new THREE.Color(0x000000), travel: Math.random(),
             light, screen, pool, bulb, packets, path, cable, fans: body.userData.fans };
  }
  const pcs = { main: pc('main', -1, 1), kali: pc('kali', 1, 0.88) };

  function update(states) {
    for (const [name, machine] of Object.entries(pcs)) {
      machine.state = states[name] || 'OFF';
      machine.screen.map = SCREENS[machine.state];
    }
  }

  // ---------- framing ----------
  let distance = 12;
  function fit() {
    const width = stage.clientWidth, height = stage.clientHeight;
    if (!width || !height) return;
    renderer.setPixelRatio(Math.min(devicePixelRatio, 2));
    renderer.setSize(width, height, false);
    camera.aspect = width / height;
    // Pull back until both PCs fit, however narrow the screen is.
    distance = Math.max(8.4, 5.5 / (camera.aspect * Math.tan(THREE.MathUtils.degToRad(camera.fov / 2))));
    camera.updateProjectionMatrix();
  }
  new ResizeObserver(fit).observe(stage);
  fit();

  const pointer = new THREE.Vector2(0, 0), ray = new THREE.Raycaster();
  let lean = 0;
  const hovered = event => {
    const area = canvas.getBoundingClientRect();
    pointer.set((event.clientX - area.left) / area.width * 2 - 1, -(event.clientY - area.top) / area.height * 2 + 1);
    ray.setFromCamera(pointer, camera);
    return ray.intersectObjects(hitboxes)[0]?.object.userData.name;
  };
  canvas.addEventListener('pointermove', event => { canvas.style.cursor = hovered(event) ? 'pointer' : ''; });
  canvas.addEventListener('pointerleave', () => pointer.set(0, 0));
  canvas.addEventListener('click', event => { const name = hovered(event); if (name) onPick(name); });

  let onScreen = true;
  new IntersectionObserver(([entry]) => { onScreen = entry.isIntersecting; }).observe(stage);

  const projected = new THREE.Vector3();
  let previous = performance.now();
  function frame(now) {
    requestAnimationFrame(frame);
    if (!onScreen || document.hidden) { previous = now; return; }
    const dt = Math.min(0.1, (now - previous) / 1000), t = now / 1000;
    previous = now;

    for (const machine of Object.values(pcs)) {
      const busy = machine.state === 'TRANSITIONING';
      const goal = busy ? (still ? 0.6 : 0.5 + 0.4 * Math.sin(t * 4)) : LEVEL[machine.state];
      machine.level += (goal - machine.level) * Math.min(1, dt * 4);
      if (GLOW[machine.state]) machine.color.lerp(GLOW[machine.state], Math.min(1, dt * 5));
      const { level, color } = machine;
      machine.light.emissive.copy(color); machine.light.emissiveIntensity = level * 2.4;
      machine.pool.material.color.copy(color); machine.pool.material.opacity = level * 0.5;
      machine.bulb.color.copy(color); machine.bulb.intensity = level * 14;
      machine.screen.color.setScalar(level < 0.02 ? 0 : 0.3 + 0.7 * level);
      machine.cable.material.color.copy(CABLE).lerp(color, 0.7 * level);
      if (!still) for (const blades of machine.fans) blades.rotation.z -= dt * level * 9;
      // Packets: a slow heartbeat while running, a stream while waking or switching.
      if (!still) machine.travel = (machine.travel + dt * (busy ? 0.55 : 0.11)) % 1;
      machine.packets.forEach((packet, i) => {
        packet.visible = level > 0.05 && (busy || i === 0);
        if (!packet.visible) return;
        machine.path.getPointAt((machine.travel + i / 3) % 1, packet.position);
        packet.material.color.copy(color);
      });
    }

    const sway = still ? 0 : Math.sin(t * 0.25) * 0.05;
    lean += (pointer.x * 0.1 - lean) * Math.min(1, dt * 3);
    camera.position.set(Math.sin(sway + lean) * distance, distance * 0.3 + 0.9, Math.cos(sway + lean) * distance);
    camera.lookAt(0, 0.8, 0);
    renderer.render(scene, camera);

    const width = stage.clientWidth, height = stage.clientHeight;
    for (const [name, tag] of Object.entries(tags)) {
      projected.copy(anchors[name]).project(camera);
      tag.style.transform = `translate(${((projected.x + 1) / 2 * width).toFixed(1)}px, ${((1 - projected.y) / 2 * height).toFixed(1)}px) translate(-50%, -100%)`;
    }
    stage.classList.add('ready');
  }
  requestAnimationFrame(frame);
  return { update };
}
