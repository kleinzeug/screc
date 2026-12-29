// What is behind everything while there is no sharp picture: slow fields of light as on the
// front page, the aperture that opens out of the red dot, and the blurred stills in it.
// One canvas, at half the resolution of the page and 30 pictures a second.

export const still = { width: 32, height: 18 };
export const stillLength = still.width * still.height * 2;  // RGB565
const interval = 1000 / 30;

// RGB565 as the Mac sends it, high byte first.
const words = bytes => Uint16Array.from({ length: bytes.length / 2 }, (_, n) => bytes[2 * n] << 8 | bytes[2 * n + 1]);

const vertex = 'attribute vec2 p; void main() { gl_Position = vec4(p, 0., 1.); }';
const pixel = `
precision highp float;
uniform vec2 size;      // of the canvas
uniform float unit;     // canvas pixels per CSS pixel
uniform float time, open, glow, fade, change, isHole;
uniform vec3 dot0;      // centre and radius
uniform vec4 frame;     // centre and size of the picture
uniform sampler2D before, after;
const vec3 red = vec3(.886, .231, .18);

vec3 field(vec3 below, vec2 at, vec3 color, float radius, vec3 place, vec4 orbit, float strength) {
  float turn = time * 6.28318;
  vec2 centre = (place.xy + orbit.xy * vec2(sin(turn / orbit.z + place.z * 1.7), cos(turn / orbit.w + place.z * .9))) * size;
  float reach = max(size.x, size.y) * radius * (1. + .05 * sin(turn / (orbit.z * .6) + place.z));
  float ring = floor(distance(at, centre) / reach * 6.) / 6.;     // steps, like contour lines
  return mix(below, color, ring < 1. ? strength * pow(1. - ring, 1.5) : 0.);
}

vec3 light(vec2 at) {
  vec3 color = vec3(.016, .024, .043);
  color = field(color, at, vec3(.094, .337, .588), .80, vec3(.12, .58, 0.), vec4(.14, .11, 47., 71.), .27);
  color = field(color, at, vec3(.071, .227, .439), .65, vec3(.88, .96, 1.), vec4(.11, .14, 56., 39.), .25);
  color = field(color, at, vec3(.102, .471, .541), .70, vec3(.55, .50, 2.), vec4(.10, .08, 69., 53.), .13);
  color = field(color, at, red, .50, vec3(.84, .44, 3.), vec4(.08, .11, 61., 43.), .15);
  float far = distance(at, dot0.xy) / unit;
  return color + red * glow * (.30 * exp(-far / 90.) + .10 * exp(-far / 320.));
}

// Bicubic, so that 32 x 18 pixels become soft light and not a chessboard.
vec3 soft(sampler2D image, vec2 at) {
  const vec2 count = vec2(${still.width}., ${still.height}.);
  vec2 place = at * count - .5, cell = floor(place), f = place - cell, g = 1. - f;
  vec2 w0 = g * g * g / 6., w1 = (4. - 6. * f * f + 3. * f * f * f) / 6.;
  vec2 w3 = f * f * f / 6., w2 = 1. - w0 - w1 - w3;
  vec2 a = w0 + w1, b = w2 + w3;
  vec2 u = (cell - .5 + w1 / a) / count, v = (cell + 1.5 + w3 / b) / count;
  return a.y * (a.x * texture2D(image, u).rgb + b.x * texture2D(image, vec2(v.x, u.y)).rgb)
       + b.y * (a.x * texture2D(image, vec2(u.x, v.y)).rgb + b.x * texture2D(image, v).rgb);
}

vec3 picture(vec2 at) {
  vec2 place = (at - frame.xy) / frame.zw + .5;
  place += .006 * vec2(sin(time * .9 + place.y * 7.), cos(time * .7 + place.x * 6.));
  vec2 inside = clamp(place, 0., 1.);
  vec3 color = mix(soft(before, inside), soft(after, inside), change);
  float out0 = length((place - inside) * frame.zw) / unit;
  // Beside the picture its edges go on as light that fades.
  color *= mix(1., .55 * exp(-out0 / 260.), smoothstep(0., 40., out0));
  return color * .86;
}

void main() {
  vec2 at = vec2(gl_FragCoord.x, size.y - gl_FragCoord.y);
  vec3 color = light(at);
  float alpha = 1.;
  if (open > 0.) {
    // Seven blades that turn as they open.
    vec2 q = at - dot0.xy;
    float sector = 6.28318 / 7., angle = atan(q.y, q.x) + 1.9 * (1. - open);
    float blades = cos(floor(.5 + angle / sector) * sector - angle) * length(q);
    float far = mix(length(q), blades, smoothstep(0., .12, open) * .92);
    vec2 corner = max(dot0.xy, size - dot0.xy);
    float radius = mix(dot0.z, length(corner) * 1.02, open * open * open);
    float edge = smoothstep(1.5 * unit, -1.5 * unit, far - radius);
    float rim = exp(-abs(far - radius) / (unit * mix(5., 34., open))) * (1. - smoothstep(.55, 1., open));
    float inner = edge * exp(-(radius - far) / (unit * 60.)) * (1. - open);
    vec3 seen = isHole > .5 ? vec3(0.) : mix(color, picture(at), fade);
    seen = mix(seen, red, (1. - smoothstep(0., .10, open)));       // it starts as the dot
    seen += red * inner * .5 * smoothstep(0., .15, open);  // the dot itself is flat
    alpha = isHole > .5 ? 1. - edge * smoothstep(.0, .10, open) : 1.;
    color = mix(color, seen, edge) + red * rim;
    if (isHole > .5) color = mix(light(at), red, edge * (1. - smoothstep(0., .10, open))) * alpha + red * rim * .8;
    alpha = min(1., alpha + rim * .8);
  }
  float noise = fract(sin(dot(gl_FragCoord.xy, vec2(12.9898, 78.233))) * 43758.5453);
  gl_FragColor = vec4(color + (noise - .5) * .014 * alpha, alpha);
}`;

const ease = t => t < 0.5 ? 4 * t ** 3 : 1 - (2 - 2 * t) ** 3 / 2;
const isCalm = () => matchMedia('(prefers-reduced-motion: reduce)').matches;

export class Scene {
  isOpen = false;
  #canvas; #plain; #dot; #frameOf;
  #gl = null; #at = {}; #textures = [];
  #values = { open: 0, change: 1, fade: 1, isHole: 0 };
  #motions = new Map();
  #hole = null; #request = 0; #last = 0; #isRunning = false; #hasStill = false;

  // `dot`: the element it opens from. `frameOf(size)`: where a picture of that size will be,
  // in CSS pixels.
  constructor(canvas, plain, dot, frameOf) {
    this.#canvas = canvas;
    this.#plain = plain;
    this.#dot = dot;
    this.#frameOf = frameOf;
    try { this.#prepare(); } catch (error) { console.info(`scene: ${error.message}`); this.#gl = null; }
    document.documentElement.classList.toggle('plain', !this.#gl);
    canvas.addEventListener('webglcontextlost', event => { event.preventDefault(); this.#gl = null; document.documentElement.classList.add('plain'); });
    addEventListener('resize', () => this.#wake());
    document.addEventListener('visibilitychange', () => this.#wake());
  }

  #prepare() {
    const gl = this.#canvas.getContext('webgl', { alpha: true, antialias: false, depth: false, powerPreference: 'low-power' });
    if (!gl) throw new Error('no WebGL');
    const program = gl.createProgram();
    for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, pixel]]) {
      const shader = gl.createShader(type);
      gl.shaderSource(shader, source);
      gl.compileShader(shader);
      if (!gl.getShaderParameter(shader, gl.COMPILE_STATUS)) throw new Error(gl.getShaderInfoLog(shader) ?? 'no shader');
      gl.attachShader(program, shader);
    }
    gl.linkProgram(program);
    if (!gl.getProgramParameter(program, gl.LINK_STATUS)) throw new Error('not linked');
    gl.useProgram(program);
    gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer());
    gl.bufferData(gl.ARRAY_BUFFER, new Float32Array([-1, -1, 3, -1, -1, 3]), gl.STATIC_DRAW);
    gl.enableVertexAttribArray(gl.getAttribLocation(program, 'p'));
    gl.vertexAttribPointer(gl.getAttribLocation(program, 'p'), 2, gl.FLOAT, false, 0, 0);
    for (const name of ['size', 'unit', 'time', 'open', 'glow', 'fade', 'change', 'isHole', 'dot0', 'frame', 'before', 'after']) {
      this.#at[name] = gl.getUniformLocation(program, name);
    }
    gl.pixelStorei(gl.UNPACK_ALIGNMENT, 2);
    this.#textures = [0, 1].map(() => {
      const texture = gl.createTexture();
      gl.bindTexture(gl.TEXTURE_2D, texture);
      for (const [name, value] of [[gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE], [gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE],
        [gl.TEXTURE_MIN_FILTER, gl.LINEAR], [gl.TEXTURE_MAG_FILTER, gl.LINEAR]]) gl.texParameteri(gl.TEXTURE_2D, name, value);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGB, still.width, still.height, 0, gl.RGB, gl.UNSIGNED_SHORT_5_6_5, null);
      return texture;
    });
    this.#gl = gl;
  }

  // Runs only while it can be seen.
  start() { this.#isRunning = true; this.#canvas.hidden = !this.#gl; this.#wake(); }
  stop() { this.#isRunning = false; cancelAnimationFrame(this.#request); this.#request = 0; this.#canvas.hidden = true; this.#plain.hidden = true; }

  // Slides over into the one before.
  show({ width, height, pixels }) {
    this.picture = { width, height };
    if (this.#gl) {
      const gl = this.#gl;
      this.#textures.reverse();
      gl.bindTexture(gl.TEXTURE_2D, this.#textures[1]);
      gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGB, still.width, still.height, 0, gl.RGB, gl.UNSIGNED_SHORT_5_6_5, words(pixels));
      this.#values.change = 0;
      this.#move('change', 1, this.#hasStill ? 1400 : 0);
    } else {
      const image = new ImageData(still.width, still.height);
      words(pixels).forEach((word, n) => image.data.set(
        [(word >> 11) * 255 / 31, (word >> 5 & 63) * 255 / 63, (word & 31) * 255 / 31, 255], 4 * n));
      this.#plain.getContext('2d').putImageData(image, 0, 0);
    }
    this.#hasStill = true;
    this.#wake();
  }

  // Out of the dot, onto the stills, or right through to what lies beneath.
  open(isHole = false) {
    if (this.isOpen) return Promise.resolve();
    this.isOpen = true;
    this.#hole = this.#dot.getBoundingClientRect();  // it may go away meanwhile
    this.#values.isHole = +isHole;
    if (!this.#gl) { this.#plain.hidden = isHole; return Promise.resolve(); }
    if (!isCalm()) return this.#move('open', 1, 1500, ease, 0);
    if (isHole) return Promise.resolve();
    this.#values.open = 1;
    return this.#move('fade', 1, 500, t => t, 0);
  }

  close() {
    if (!this.isOpen) return;
    this.isOpen = false;
    this.#plain.hidden = true;
    this.#hasStill = false;
    if (this.#values.isHole || isCalm() || !this.#isRunning) { this.#motions.delete('open'); this.#values.open = 0; }
    else this.#move('open', 0, 700, ease);
    this.#wake();
  }

  #move(name, to, duration, curve = t => t, from = this.#values[name]) {
    this.#motions.get(name)?.done();
    this.#values[name] = from;
    return new Promise(done => {
      this.#motions.set(name, { from, to, duration, curve, start: performance.now(), done });
      this.#wake();
    });
  }

  #wake() {
    if (this.#request || !this.#isRunning || !this.#gl || document.hidden) return;
    this.#last = 0;
    this.#request = requestAnimationFrame(now => this.#frame(now));
  }

  #frame(now) {
    this.#request = 0;
    if (!this.#isRunning || !this.#gl || document.hidden) return;
    // Every second picture; at 120 Hz every fourth.
    if (now - this.#last > interval - 4) {
      this.#last = now;
      for (const [name, motion] of this.#motions) {
        const part = motion.duration ? Math.min(1, Math.max(0, (now - motion.start) / motion.duration)) : 1;
        this.#values[name] = motion.from + (motion.to - motion.from) * motion.curve(part);
        if (part === 1) { this.#motions.delete(name); motion.done(); }
      }
      this.#draw(now);
    }
    // Still, for people who prefer that: only when something changes.
    if (isCalm() && !this.#motions.size) return;
    this.#request = requestAnimationFrame(time => this.#frame(time));
  }

  #draw(now) {
    const gl = this.#gl, at = this.#at, canvas = this.#canvas;
    const [width, height] = [canvas.clientWidth, canvas.clientHeight];
    if (!width || !height) return;
    const unit = Math.min(devicePixelRatio, 2) / 2;
    const [w, h] = [Math.round(width * unit), Math.round(height * unit)];
    if (canvas.width !== w || canvas.height !== h) { canvas.width = w; canvas.height = h; }
    gl.viewport(0, 0, w, h);
    // It closes onto the dot, wherever that is by now.
    const box = this.isOpen ? this.#hole : this.#dot.getBoundingClientRect();
    const frame = this.#frameOf(this.picture ?? { width: 16, height: 9 });
    const time = isCalm() ? 11 : now / 1000;
    gl.uniform2f(at.size, w, h);
    gl.uniform1f(at.unit, unit);
    gl.uniform1f(at.time, time);
    gl.uniform1f(at.glow, isCalm() ? 1 : 0.8 + 0.35 * Math.sin(time * 2.4));
    gl.uniform3f(at.dot0, (box.x + box.width / 2) * unit, (box.y + box.height / 2) * unit, box.width / 2 * unit);
    gl.uniform4f(at.frame, (frame.x + frame.width / 2) * unit, (frame.y + frame.height / 2) * unit, frame.width * unit, frame.height * unit);
    for (const name of ['open', 'change', 'fade', 'isHole']) gl.uniform1f(at[name], this.#values[name]);
    this.#textures.forEach((texture, n) => { gl.activeTexture(gl.TEXTURE0 + n); gl.bindTexture(gl.TEXTURE_2D, texture); });
    gl.uniform1i(at.before, 0);
    gl.uniform1i(at.after, 1);
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  }
}
