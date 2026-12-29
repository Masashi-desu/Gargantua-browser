// Schwarzschild rays from a distant observer. All lengths use the horizon radius.
// Columns cluster around the critical impact parameter b = 3√3/2. Rows are
// equally spaced angles along a ray, through three crossings of the disc plane.
function traceLight(columns = 769, halfTurn = 160) {
  const table = new Float32Array(columns * (3 * halfTurn + 1));
  const deflection = new Float32Array(columns);
  const step = Math.PI / halfTurn;
  const acceleration = u => 1.5 * u * u - u;

  for (let x = 0; x < columns; x++) {
    const t = x * 3 / (columns - 1) - 1;
    const b = (1 + t * Math.abs(t)) * 1.5 * Math.sqrt(3);
    // u = 1/r, starting at infinity. Fourth-order Runge–Kutta keeps
    // near-critical rays accurate through all three disc crossings.
    let u = b === 0 ? 1 : 0;
    let v = b === 0 ? 0 : 1 / b;
    let i = x + columns;
    for (; i < table.length && u < 1; i += columns) {
      const a1 = acceleration(u);
      const v2 = v + step * a1 / 2;
      const a2 = acceleration(u + step * v / 2);
      const v3 = v + step * a2 / 2;
      const a3 = acceleration(u + step * v2 / 2);
      const v4 = v + step * a3;
      const a4 = acceleration(u + step * v3);
      u += step * (v + 2 * v2 + 2 * v3 + v4) / 6;
      v += step * (a1 + 2 * a2 + 2 * a3 + a4) / 6;
      if (u <= 0) {
        // Interpolate the return to infinity between samples. A straight
        // ray would leave at π, so only the excess angle bends the sky.
        const last = table[i - columns];
        const sample = (i - x) / columns - 1 + last / (last - u);
        deflection[x] = sample * step - Math.PI;
        break;
      }
      table[i] = Math.min(1, u);
    }
    // After capture, clamp to the horizon to prevent false intersections.
    if (u >= 1) {
      for (; i < table.length; i += columns) table[i] = 1;
    }
  }
  return { table, deflection, columns, rows: 3 * halfTurn + 1 };
}

// Text and images lie behind the hole at z = -distance, in horizon
// radii. On the integrated ray, z = cos(phi) / u. Its first crossing gives
// the transverse source coordinate sin(phi) / u. Keep its sign: rays that
// cross the optical axis (phi > pi) see the opposite side of the source.
function projectRearPlane({ table, columns, rows }, distance = 8.5) {
  // Missed rays and grazing intersections lie outside the visible field.
  // Clamp them to a finite, invisible value for linear texture filtering.
  const result = new Float32Array(columns).fill(-8);
  const halfTurn = (rows - 1) / 3;
  const step = Math.PI / halfTurn;
  const shadow = 1.5 * Math.sqrt(3);
  for (let x = Math.floor((columns - 1) / 3) + 1; x < columns; x++) {
    let i = Math.floor(halfTurn / 2);
    let last = Math.cos(i * step) + distance * table[i * columns + x];
    for (++i; i <= 1.5 * halfTurn; i++) {
      const u = table[i * columns + x];
      if (!u) break;
      const side = Math.cos(i * step) + distance * u;
      if (side <= 0) {
        const phi = (i - 1 + last / (last - side)) * step;
        result[x] = Math.max(-8, -distance * Math.tan(phi) / shadow);
        break;
      }
      last = side;
    }
  }
  return result;
}

function createBlackHole(canvas, capacity = 1) {
  const gl = canvas.getContext("webgl2", {
    alpha: false, antialias: false, depth: false, powerPreference: "low-power",
    failIfMajorPerformanceCaveat: true,
  });
  if (!gl) return null;

  const vertex = `#version 300 es
    void main() {
      vec2 p = vec2(gl_VertexID == 1 ? 3.0 : -1.0, gl_VertexID == 2 ? 3.0 : -1.0);
      gl_Position = vec4(p, 0., 1.);
    }`;
  const fragment = `#version 300 es
    precision highp float;
    uniform highp sampler2D paths, grain, bends, typeAtlas, previewArt;
    uniform vec2 center, skyOffset;
    uniform float scale, skyScale, time, tilt;
    uniform float focus, pinned;
    uniform int textCount, firstBody;
    const int capacity = ${Math.max(1, capacity)};
    uniform vec4 textBox[capacity], textUV[capacity];
    uniform float weight[capacity];
    uniform vec4 previewRect;
    uniform float previewWeight;
    out vec4 color;

    const float PI = 3.14159265;
    float noise(vec2 p) {
      return textureLod(grain, (p + 0.5) / 256., 0.).r;
    }

    // Advect turbulent filaments in two layers. The inner gas flows faster.
    float emission(float u, float azimuth, float blur) {
      if (u < 0.045 || u > 0.514) return 0.;
      float r = 1. / u;
      float s = log(r / 2.65);
      float slow = azimuth - time * .044 + s * 2.;
      float fast = azimuth - time * .126 + s * 3.;
      vec2 orbit = vec2(sin(fast), cos(fast));
      vec2 drift = vec2(sin(slow), cos(slow));
      vec2 q = 3. * orbit + s * 8.;
      float mist = noise(q) + .5 * noise(q * 2.7) + .23 * noise(q * 7.);
      float h = s + .036 * (mist - .865) + .009 * (noise(orbit * 17. + s * 42.) - .5);
      vec2 flow = vec2(orbit.x * 10. + drift.y * 7., h * 33. + orbit.y * 3.);
      float clumps = (noise(flow) - .5) + .64 * (noise(2.31 * flow) - .5)
                   + .34 * (noise(6.73 * flow) - .5);
      float strand = (noise(vec2(drift.y * 1.7, h * 115.)) - .5) / (1. + 15000. * blur * blur);
      float fine = (noise(vec2(orbit.x * 4., h * 270.)) - .5) / (1. + 86000. * blur * blur);
      float density = exp(1.62 * clumps + 1.52 * strand + 1.7 * fine + 1.19 * (mist - .87));
      density = mix(density, 1.12, .84 * smoothstep(.011, .065, blur));
      float edge = smoothstep(1.99, 2.96, r + .22 * (mist - .87)) * (1. - smoothstep(12., 22., r));
      return edge * density * exp(-2.55 * s);
    }

    // These cells live on the source plane, behind the lens.
    float stars(vec2 p, float density) {
      vec2 cell = floor(p);
      vec2 variance = textureLod(grain, (cell + 0.5) / 256., 0.).rg;
      vec2 offset = fract(variance * 37.) * 0.7 + 0.15;
      vec2 delta = fract(p) - offset;
      // Integrate a Gaussian star over the projected pixel footprint. Near
      // the ring the beam can be very long in just one direction.
      vec2 dx = dFdx(p), dy = dFdy(p);
      mat2 beam = mat2(1.) + (820. / 6.) * (outerProduct(dx, dx) + outerProduct(dy, dy));
      float core = exp(-820. * dot(delta, inverse(beam) * delta)) * inversesqrt(determinant(beam));
      return step(1. - density, variance.x) * pow(variance.y, 4.) *
        (core + 0.084 * exp(-dot(delta, delta) * 65.));
    }

    vec3 sky(vec2 p) {
      float dust = noise(p * 1.7) * 0.5 + noise(p * 5.1) * 0.27
                 + noise(p * 13.) * 0.13 + noise(p * 34.) * 0.1;
      float points = stars(p * 7., 0.16) + 0.88 * stars(p * 16., 0.3)
                   + 0.63 * stars(p * 32., 0.27);
      return vec3(.008, .011, .017) + vec3(.085, .097, .15) * dust * dust
           + vec3(1.74, 1.78, 1.88) * points;
    }

    // Sample the type at the source point, never at the screen pixel.
    // Derivatives are evaluated before the rectangle tests for minification.
    float readText(vec2 point, int start, int end) {
      vec2 dx = dFdx(point), dy = dFdy(point);
      for (int i = start; i < end; ++i) {
        vec4 rect = textBox[i];
        vec2 local = (point - rect.xy) / rect.zw;
        if (all(greaterThanEqual(local, vec2(0.))) && all(lessThanEqual(local, vec2(1.)))) {
          vec4 slot = textUV[i];
          vec2 factor = slot.zw / rect.zw;
          float cover = textureGrad(typeAtlas, slot.xy + slot.zw * local, dx * factor, dy * factor).a;
          return weight[i] * pow(cover, .78);
        }
      }
      return 0.;
    }

    void main() {
      // Image plane in units of the black hole's apparent shadow radius.
      vec2 pos = (gl_FragCoord.xy - center) / scale;
      vec2 p = mat2(.978148, -.207912, .207912, .978148) * pos;
      float b = max(length(p), .00001);
      vec2 d = p / b;
      float elevation = tan(tilt);
      // The disc plane is y + z tan(tilt) = 0. A ray intersects it at
      // angles a, a + π, a + 2π, alternating between top and underside.
      float a = atan(elevation, -d.y);
      float phi = atan(d.x * sin(a), cos(a) / cos(tilt));
      float t = (1. + sign(b - 1.) * sqrt(abs(b - 1.))) / 3.;
      vec2 size = vec2(textureSize(paths, 0));
      vec2 uv = vec2(t, a / (3. * PI));
      vec2 stride = vec2(0., 1. / 3.);
      vec3 hit;
      for (int i = 0; i < 3; ++i) {
        vec2 coord = ((uv + float(i) * stride) * (size - 1.) + .5) / size;
        hit[i] = texture(paths, coord).r;
      }
      vec3 blur = fwidth(hit) / max(hit, vec3(.001));
      float primary = emission(hit.x, phi, blur.x);
      float secondary = emission(hit.y, phi + PI, blur.y);
      float third = emission(hit.z, phi, blur.z);
      float gas = (primary + 0.46 * secondary + 0.22 * third) * (1. - smoothstep(4., 5., b));
      // Artistic brightness, photon ring and lens glow.
      float boost = 1. - .34 * d.x;
      float edge = abs(b - 1.);
      float band = abs(p.y + elevation * 1.26);
      float halo = exp(-3.6 * edge) * smoothstep(.64, 1.15, b);
      float streak = exp(-band * 7.5) * exp(-abs(p.x) * .42) * (1. - smoothstep(.08, .4, elevation));
      float photon = exp(-edge * 210.) + .22 * exp(-edge * 38.);
      float glow = exp(-abs(b - 1.31) * 4.1) * smoothstep(.5, 1.2, b) * (.77 + p.y * .13) * boost;
      float scatter = exp(-abs(b - 1.31) * 2.6) * smoothstep(.82, 1.24, b);
      float flare = exp(-length((p + vec2(1.27, 0.)) * vec2(.68, 1.25)) * 2.2) * smoothstep(.6, 1.37, b);
      float mist = .78 + .33 * noise(pos * 4.) + .14 * noise(pos * 13.);
      vec3 light = vec3(1., .49, .19) * (gas * 3.03 * boost + 1.44 * photon)
                 + vec3(1., .47, .19) * (.17 * halo + .76 * glow + 2.24 * streak)
                 + vec3(1., .74, .57) * 1.6 * exp(-band * 45.) * streak
                 + vec3(1., .59, .36) * (.20 * scatter + .55 * flare) * mist;
      light += vec3(.089, .072, .053) * (glow + .97 * streak + halo) * gas;
      // Project escaping rays onto a distant star field. Continue the
      // weak-field 1/b falloff beyond the outer edge of the ray table.
      vec3 ray = texture(bends, vec2((t * (size.x - 1.) + .5) / size.x, .5)).rgb;
      float bend = ray.x;
      float sourceRadius = b - 3.25 * bend * min(1., 5. / b);
      // Zoom the lens without magnifying the distant sky or its scroll offset.
      vec2 source = pos / b * sourceRadius * skyScale + skyOffset + vec2(-.86, -1.30);
      vec3 background = sky(source) * smoothstep(1.02, 1.16, b) * exp(-gas * 4.);
      vec3 mapped = 1. - exp(-light * (0.73 + vec3(.10, .245, .51) * light.r));
      mapped += vec3(.078, .065, .056) * scatter * mist;
      float grit = noise(gl_FragCoord.xy) - .5;
      float exposure = mix(1., mix(.86, .37, pinned), focus);
      vec3 scene = (background + grit * (.017 + .054 * mapped.r)) * exposure;

      // Both the preview and the paragraphs intersect the same rear plane.
      // Negative source radii sample the image across the optical axis.
      vec2 dir = vec2(pos.x, -pos.y) / b;
      float outer = 1. - smoothstep(1.53, 2.34, b);
      vec2 rearPoint = dir * mix(b, ray.z, outer);
      float transmission = smoothstep(1.19, 1.29, b) * exp(-.85 * gas - 1.9 * streak);
      float visibility = smoothstep(-5., -2., ray.z) * transmission;
      if (previewWeight > 0.) {
        vec2 local = (rearPoint - previewRect.xy) / previewRect.zw;
        vec4 art = texture(previewArt, local, -.55);
        if (all(greaterThanEqual(local, vec2(0.))) && all(lessThanEqual(local, vec2(1.)))) {
          // The HTML fades back over the undistorted pixels from 2.34 to 2.64.
          float field = 1. - smoothstep(2.64, 2.68, b);
          scene = mix(scene, art.rgb, art.a * visibility * previewWeight * field);
        }
      }
      // The accretion disc and its glow are in front of the browser image.
      scene += mapped * exposure;
      if (textCount > 0) {
        vec3 warm = vec3(1., .91, .75);
        if (firstBody > 0) {
          float introField = 1. - smoothstep(2.3, 3.3, b);
          float strength = smoothstep(.45, 1., focus);
          float radial = mix(b, ray.y, strength * introField);
          float coverage = readText(dir * radial, 0, firstBody);
          float visible = smoothstep(-8., -4., ray.y) * mix(1., transmission, strength);
          scene = mix(scene, mix(vec3(.86), warm, introField), coverage * visible);
        }
        if (textCount > firstBody) {
          float coverage = readText(rearPoint, firstBody, textCount);
          float field = clamp((2.64 - b) / .3, 0., 1.);
          scene = mix(scene, mix(vec3(.69, .69, .7), warm, outer), coverage * visibility * field);
        }
      }
      color = vec4(scene, 1.);
    }`;

  const program = gl.createProgram();
  for (const [type, source] of [[gl.VERTEX_SHADER, vertex], [gl.FRAGMENT_SHADER, fragment]]) {
    const shader = gl.createShader(type);
    gl.shaderSource(shader, source);
    gl.compileShader(shader);
    gl.attachShader(program, shader);
    gl.deleteShader(shader);
  }
  gl.linkProgram(program);
  if (!gl.getProgramParameter(program, gl.LINK_STATUS)) {
    console.warn(gl.getProgramInfoLog(program));
    gl.deleteProgram(program);
    return null;
  }
  gl.useProgram(program);
  const uniform = name => gl.getUniformLocation(program, name);
  function texture(unit, name, wrap) {
    gl.activeTexture(gl.TEXTURE0 + unit);
    gl.bindTexture(gl.TEXTURE_2D, gl.createTexture());
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, wrap);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, wrap);
    gl.uniform1i(uniform(name), unit);
  }
  texture(0, "paths", gl.CLAMP_TO_EDGE);
  const rays = traceLight();
  const { table, deflection, columns, rows } = rays;
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.R16F, columns, rows, 0,
    gl.RED, gl.FLOAT, table);

  // Stable noise keeps both the stars and the flow reproducible on reload.
  const noise = new Uint8Array(256 * 256 * 2);
  let seed = 137;
  for (let i = 0; i < noise.length; i++) {
    seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0;
    noise[i] = seed >>> 24;
  }
  texture(1, "grain", gl.REPEAT);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG8, 256, 256, 0, gl.RG, gl.UNSIGNED_BYTE, noise);
  texture(2, "bends", gl.CLAMP_TO_EDGE);
  // Use a more distant plane for the opening lines so their two images
  // clear the bright disc. Keep the effect closer to the rim in articles.
  const rear = projectRearPlane(rays, 8.5);
  const body = projectRearPlane(rays, 4);
  const optical = new Float32Array(4 * columns);
  for (let i = 0; i < columns; i++) {
    optical[i * 4] = deflection[i];
    optical[i * 4 + 1] = rear[i];
    optical[i * 4 + 2] = body[i];
  }
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA16F, columns, 1, 0, gl.RGBA, gl.FLOAT, optical);
  texture(3, "typeAtlas", gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  texture(4, "previewArt", gl.CLAMP_TO_EDGE);
  gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, null);
  const filtering = gl.getExtension("EXT_texture_filter_anisotropic");
  if (filtering) {
    const limit = gl.getParameter(filtering.MAX_TEXTURE_MAX_ANISOTROPY_EXT);
    for (const unit of [3, 4]) {
      gl.activeTexture(gl.TEXTURE0 + unit);
      gl.texParameterf(gl.TEXTURE_2D, filtering.TEXTURE_MAX_ANISOTROPY_EXT, Math.min(limit, 8));
    }
  }

  const center = uniform("center"), scale = uniform("scale");
  const angle = uniform("tilt"), time = uniform("time");
  const offset = uniform("skyOffset"), skyScale = uniform("skyScale");
  const focus = uniform("focus"), pinned = uniform("pinned");
  const count = uniform("textCount"), boxes = uniform("textBox[0]"), slots = uniform("textUV[0]");
  const weights = uniform("weight[0]"), firstBody = uniform("firstBody");
  const previewRect = uniform("previewRect"), previewWeight = uniform("previewWeight");
  const draw = (x, y, radius, degrees, seconds, skyX = 0, skyY = 0, text, skyZoom = 1) => {
    gl.viewport(0, 0, canvas.width, canvas.height);
    gl.uniform2f(center, x, canvas.height - y);
    gl.uniform1f(scale, radius);
    gl.uniform1f(angle, degrees * Math.PI / 180);
    gl.uniform1f(time, seconds);
    gl.uniform2f(offset, skyX, skyY);
    gl.uniform1f(skyScale, skyZoom);
    gl.uniform1f(focus, text?.focus || 0);
    gl.uniform1f(pinned, text?.pinned || 0);
    gl.uniform1f(previewWeight, text?.previewWeight || 0);
    if (text?.previewWeight) gl.uniform4fv(previewRect, text.previewRect);
    gl.uniform1i(count, text?.count || 0);
    if (text?.count) {
      gl.uniform1i(firstBody, text.firstBody);
      gl.uniform4fv(boxes, text.boxes);
      gl.uniform4fv(slots, text.slots);
      gl.uniform1fv(weights, text.weights);
    }
    gl.drawArrays(gl.TRIANGLES, 0, 3);
  };
  function upload(unit, atlas) {
    gl.activeTexture(gl.TEXTURE0 + unit);
    gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, atlas);
    gl.generateMipmap(gl.TEXTURE_2D);
    gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR);
  }
  draw.setAtlas = atlas => upload(3, atlas);
  draw.setPreview = art => upload(4, art);
  return draw;
}

if (typeof exports !== "undefined") {
  exports.traceLight = traceLight;
  exports.projectRearPlane = projectRearPlane;
}
