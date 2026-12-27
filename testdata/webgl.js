var log = [];
{
  const canvas = document.createElement("canvas"); canvas.width = canvas.height = 32;
  const gl = canvas.getContext("webgl", { antialias: false, stencil: true, preserveDrawingBuffer: true });
  const make = (vs, fs) => {
    const p = gl.createProgram();
    for (const [t, s] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, "precision highp float;" + fs]]) { const x = gl.createShader(t); gl.shaderSource(x, s); gl.compileShader(x); if (!gl.getShaderParameter(x, gl.COMPILE_STATUS)) log.push(gl.getShaderInfoLog(x)); gl.attachShader(p, x); }
    gl.bindAttribLocation(p, 0, "p"); gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) log.push("link " + gl.getProgramInfoLog(p));
    gl.useProgram(p);
    return p;
  };
  const vertices = (list, size = 2, at = 0) => { gl.bindBuffer(gl.ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(list), gl.STATIC_DRAW); gl.enableVertexAttribArray(at); gl.vertexAttribPointer(at, size, gl.FLOAT, false, 0, 0); };
  const pixels = () => { const out = new Uint8Array(32 * 32 * 4); gl.readPixels(0, 0, 32, 32, gl.RGBA, gl.UNSIGNED_BYTE, out); return out; };
  const show = (name, ...points) => {
    const all = pixels(); let filled = 0;
    for (let i = 0; i < all.length; i += 4) if (all[i] || all[i + 1] || all[i + 2]) filled++;
    log.push(`${name} ${filled} ${points.map(([x, y]) => [...all.slice((y * 32 + x) * 4, (y * 32 + x) * 4 + 4)].map((v) => Math.round(v / 5)).join(".")).join(" ")} e${gl.getError()}`);
  };
  const reset = () => { gl.clearColor(0, 0, 0, 1); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT); };
  const plain = "attribute vec4 p;void main(){gl_Position=p;}", full = [-1, -1, 1, -1, -1, 1, 1, 1];
  gl.clearColor(0.2, 0.4, 0.6, 0.5); gl.clear(gl.COLOR_BUFFER_BIT); show("clear", [3, 3]);

  let p = make("attribute vec4 p;attribute vec3 c;varying vec3 v;void main(){v=c;gl_Position=p;}", "varying vec3 v;void main(){gl_FragColor=vec4(v,1.);}");
  reset(); vertices([-0.9, -0.8, 0.9, -0.7, 0.1, 0.95]); vertices([1, 0, 0, 0, 1, 0, 0, 0, 1], 3, gl.getAttribLocation(p, "c")); gl.drawArrays(gl.TRIANGLES, 0, 3); show("triangle", [16, 10], [6, 4], [26, 5], [17, 26]);
  reset(); vertices([-1, -1, 0, 1, 4, -4, 0, 4, -1, 1, 0, 1, 4, 4, 0, 4], 4); vertices([1, 0, 0, 0, 1, 0, 1, 0, 0, 0, 1, 0], 3, gl.getAttribLocation(p, "c")); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); show("perspective", [4, 16], [16, 16], [28, 16]);
  reset(); vertices([-1, -1, 0, 1, 1, -1, 0, 1, 0, 0.5, 0, -1], 4); gl.drawArrays(gl.TRIANGLES, 0, 3); show("behind", [16, 2], [3, 1], [16, 20]);
  gl.disableVertexAttribArray(gl.getAttribLocation(p, "c"));

  p = make(plain, "uniform vec4 u;void main(){gl_FragColor=u;}");
  const u = gl.getUniformLocation(p, "u"), quad = (z, ...color) => { vertices(full.flatMap((v, i) => (i % 2 ? [v, z] : [v])), 3); gl.uniform4fv(u, color); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); };
  reset(); vertices([-0.5, -0.5, 0.5, -0.5, 0.5, 0.5, -0.5, 0.5]); gl.uniform4f(u, 1, 1, 0, 1);
  gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER, gl.createBuffer()); gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, new Uint16Array([9, 0, 1, 2, 0, 2, 3]), gl.STATIC_DRAW); gl.drawElements(gl.TRIANGLES, 6, gl.UNSIGNED_SHORT, 2); show("elements", [8, 8], [7, 8], [23, 23], [24, 23]);
  gl.drawElements(gl.TRIANGLES, 7, gl.UNSIGNED_SHORT, 0); show("bad index", [0, 0]);
  gl.enable(gl.DEPTH_TEST); reset(); quad(0, 1, 0, 0, 1); quad(0.5, 0, 1, 0, 1); show("depth", [5, 5]); quad(-0.5, 0, 0, 1, 1); show("nearer", [5, 5]);
  gl.depthFunc(gl.GREATER); gl.depthMask(false); quad(0.9, 1, 1, 1, 1); quad(0, 0, 1, 1, 1); show("greater", [5, 5]); gl.depthFunc(gl.LESS); gl.depthMask(true); gl.disable(gl.DEPTH_TEST);
  gl.enable(gl.BLEND); reset(); quad(0, 0.8, 0.2, 0.4, 1); gl.blendFunc(gl.SRC_ALPHA, gl.ONE_MINUS_SRC_ALPHA); quad(0, 0, 1, 0, 0.25); show("blend", [9, 9]);
  gl.blendEquation(gl.FUNC_REVERSE_SUBTRACT); gl.blendFunc(gl.ONE, gl.ONE); quad(0, 0.1, 0.1, 0.5, 0); show("subtract", [9, 9]); gl.blendEquation(gl.FUNC_ADD);
  gl.blendColor(0.5, 0.5, 0.5, 0.5); gl.blendFuncSeparate(gl.CONSTANT_COLOR, gl.DST_COLOR, gl.ZERO, gl.ONE); quad(0, 1, 0, 1, 0); show("constant", [9, 9]); gl.disable(gl.BLEND);
  gl.enable(gl.SCISSOR_TEST); reset(); gl.scissor(4, 5, 6, 7); quad(0, 1, 1, 1, 1); show("scissor", [4, 5], [9, 11], [10, 11], [3, 5]); gl.scissor(0, 0, 32, 32); gl.disable(gl.SCISSOR_TEST);
  gl.enable(gl.STENCIL_TEST); reset(); gl.stencilFunc(gl.ALWAYS, 3, 255); gl.stencilOp(gl.KEEP, gl.KEEP, gl.REPLACE); vertices([-0.5, -0.5, 0.5, -0.5, 0, 0.5]); gl.drawArrays(gl.TRIANGLES, 0, 3);
  gl.stencilFunc(gl.NOTEQUAL, 3, 255); gl.stencilOp(gl.KEEP, gl.KEEP, gl.INCR); quad(0, 0, 1, 0, 1); show("stencil", [16, 12], [2, 2]); gl.disable(gl.STENCIL_TEST);
  gl.colorMask(true, false, true, true); reset(); quad(0, 1, 1, 1, 1); show("mask", [1, 1]); gl.colorMask(true, true, true, true);
  gl.enable(gl.CULL_FACE); reset(); vertices([-1, -1, 1, -1, 0, 1]); gl.drawArrays(gl.TRIANGLES, 0, 3); show("front", [16, 9]); gl.cullFace(gl.FRONT); reset(); gl.drawArrays(gl.TRIANGLES, 0, 3); show("culled", [16, 9]); gl.disable(gl.CULL_FACE);
  reset(); gl.viewport(8, 8, 8, 16); quad(0, 1, 1, 1, 1); show("viewport", [8, 8], [15, 23], [16, 23]); gl.viewport(0, 0, 32, 32);
  reset(); vertices([-0.8, -0.8, 0.7, 0.4]); gl.drawArrays(gl.LINES, 0, 2); show("line");
  reset(); vertices([0, 0, 0.9, 0.1, 0.4, 0.8, -0.6, 0.7, -0.9, -0.5]); gl.drawArrays(gl.TRIANGLE_FAN, 0, 5); show("fan", [20, 20], [2, 12]);

  p = make("attribute vec4 p;void main(){gl_PointSize=8.;gl_Position=p;}", "void main(){vec2 d=gl_PointCoord-.5;if(dot(d,d)>.25)discard;gl_FragColor=vec4(gl_PointCoord,1.,1.);}");
  reset(); vertices([0, 0]); gl.drawArrays(gl.POINTS, 0, 1); show("point", [13, 14], [18, 18]);

  p = make("attribute vec4 p;varying vec2 t;uniform mat4 m[2];void main(){t=p.xy*.5+.5;int i=1;gl_Position=m[i]*p;}", "varying vec2 t;uniform sampler2D s;uniform vec2 k;void main(){gl_FragColor=texture2D(s,t*k);}");
  const texture = (w, h, format, type, data, filter = gl.NEAREST) => { gl.bindTexture(gl.TEXTURE_2D, gl.createTexture()); gl.texImage2D(gl.TEXTURE_2D, 0, format, w, h, 0, format, type, data); for (const n of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(gl.TEXTURE_2D, n, filter); };
  const identity = [1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1];
  gl.uniformMatrix4fv(gl.getUniformLocation(p, "m"), false, [...identity, ...identity]); const k = gl.getUniformLocation(p, "k"); gl.uniform2f(k, 1, 1);
  const square = (name, ...at) => { reset(); vertices(full); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); show(name, ...at); };
  const four = new Uint8Array([255, 0, 0, 255, 0, 255, 0, 255, 0, 0, 255, 255, 255, 255, 255, 255]), corners = [[4, 4], [28, 4], [4, 28], [28, 28]];
  texture(2, 2, gl.RGBA, gl.UNSIGNED_BYTE, four); square("nearest", ...corners);
  texture(2, 2, gl.RGBA, gl.UNSIGNED_BYTE, four, gl.LINEAR); square("linear", [16, 16], [12, 5], [0, 0]);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.MIRRORED_REPEAT); gl.uniform2f(k, 2, 1); square("mirror", [4, 4], [28, 4]); gl.uniform2f(k, 1, 1);
  gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, true); texture(2, 2, gl.RGBA, gl.UNSIGNED_BYTE, four); square("flipped", ...corners); gl.pixelStorei(gl.UNPACK_FLIP_Y_WEBGL, false);
  texture(1, 1, gl.RGB, gl.UNSIGNED_SHORT_5_6_5, new Uint16Array([0x8410])); square("565", [3, 3]);
  texture(1, 1, gl.LUMINANCE_ALPHA, gl.UNSIGNED_BYTE, new Uint8Array([100, 50])); square("luminance", [3, 3]);
  texture(3, 3, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array(36).fill(200)); square("incomplete", [3, 3]); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_T, gl.CLAMP_TO_EDGE); square("clamped", [3, 3]);
  const checks = new Uint8Array(64 * 64 * 4).map((_, i) => (i % 4 === 3 || ((i >> 2) + (i >> 8)) % 2 ? 255 : 0)); texture(64, 64, gl.RGBA, gl.UNSIGNED_BYTE, checks); gl.generateMipmap(gl.TEXTURE_2D); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.LINEAR_MIPMAP_LINEAR); square("mipmap", [7, 7], [20, 3]);
  const flat = document.createElement("canvas"); flat.width = flat.height = 2; const ink = flat.getContext("2d"); ink.fillStyle = "#f80"; ink.fillRect(0, 0, 2, 1); ink.fillStyle = "#08f"; ink.fillRect(0, 1, 2, 1);
  texture(1, 1, gl.RGBA, gl.UNSIGNED_BYTE, null); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, gl.RGBA, gl.UNSIGNED_BYTE, flat); square("canvas", ...corners);
  texture(16, 16, gl.RGBA, gl.UNSIGNED_BYTE, null); const drawn = gl.getParameter(gl.TEXTURE_BINDING_2D), f = gl.createFramebuffer(); gl.bindFramebuffer(gl.FRAMEBUFFER, f); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, drawn, 0);
  const r = gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER, r); gl.renderbufferStorage(gl.RENDERBUFFER, gl.DEPTH_COMPONENT16, 16, 16); gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.RENDERBUFFER, r); log.push("status " + (gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE));
  gl.clearColor(0, 0.5, 1, 1); gl.clear(gl.COLOR_BUFFER_BIT); gl.drawArrays(gl.TRIANGLES, 0, 3); log.push("feedback e" + gl.getError()); gl.bindFramebuffer(gl.FRAMEBUFFER, null); square("rendered", [9, 9]);

  p = make(plain, "uniform samplerCube s;void main(){vec2 q=gl_FragCoord.xy/16.-1.;gl_FragColor=textureCube(s,vec3(q*.5,-1.));}");
  gl.bindTexture(gl.TEXTURE_CUBE_MAP, gl.createTexture()); for (let i = 0; i < 6; i++) gl.texImage2D(gl.TEXTURE_CUBE_MAP_POSITIVE_X + i, 0, gl.RGB, 1, 1, 0, gl.RGB, gl.UNSIGNED_BYTE, new Uint8Array([i * 40, 255 - i * 40, 9])); gl.texParameteri(gl.TEXTURE_CUBE_MAP, gl.TEXTURE_MIN_FILTER, gl.NEAREST); gl.uniform1i(gl.getUniformLocation(p, "s"), 0); square("cube", [16, 16]);
  p = make(plain, "struct L{vec3 c;float k;};uniform L l[2];uniform bool b;uniform int n;void main(){vec3 s=vec3(0.);for(int i=0;i<2;i++){if(i>=n)break;s+=l[i].c*l[i].k;}gl_FragColor=vec4(b?s:s.zyx,1.);}");
  gl.uniform3f(gl.getUniformLocation(p, "l[0].c"), 1, 0.5, 0); gl.uniform1f(gl.getUniformLocation(p, "l[0].k"), 0.5); gl.uniform3f(gl.getUniformLocation(p, "l[1].c"), 0, 0, 1); gl.uniform1f(gl.getUniformLocation(p, "l[1].k"), 0.2); gl.uniform1i(gl.getUniformLocation(p, "n"), 2); gl.uniform1i(gl.getUniformLocation(p, "b"), 1); square("lights", [2, 2]);
  log.push(Array.from({ length: gl.getProgramParameter(p, gl.ACTIVE_UNIFORMS) }, (_, i) => gl.getActiveUniform(p, i)).map((x) => `${x.name}:${x.type}:${x.size}`).sort().join(" "), gl.getUniformLocation(p, "zz"));
  gl.uniform1f(gl.getUniformLocation(p, "n"), 1); gl.enable(1); log.push("errors " + gl.getError() + " " + gl.getError());
  gl.enableVertexAttribArray(-1); log.push("no attribute " + gl.getError()); try { gl.vertexAttribPointer(1, 3, gl.FLOAT, false, 0); } catch (x) { log.push(x.name); }
  const bad = gl.createShader(gl.FRAGMENT_SHADER); gl.shaderSource(bad, "void main(){gl_FragColor=vec3(1);}"); gl.compileShader(bad); log.push(gl.getShaderParameter(bad, gl.COMPILE_STATUS), gl.getShaderInfoLog(bad).length > 0);
  const e = gl.getExtension("ANGLE_instanced_arrays"); p = make("attribute vec2 p;attribute float o;void main(){gl_Position=vec4(p*.2+vec2(o,0.),0.,1.);}", "void main(){gl_FragColor=vec4(1.);}");
  reset(); vertices(full); vertices([-0.7, 0, 0.7], 1, gl.getAttribLocation(p, "o")); e.vertexAttribDivisorANGLE(gl.getAttribLocation(p, "o"), 1); e.drawArraysInstancedANGLE(gl.TRIANGLE_STRIP, 0, 4, 3); show("instances", [5, 16], [16, 16], [10, 16]);
  log.push(canvas.getContext("webgl") === gl, canvas.getContext("2d"), canvas.toDataURL().length > 100);
  ink.drawImage(canvas, 0, 0, 32, 32, 0, 0, 2, 2); ink.clearRect(0, 0, 2, 2); ink.drawImage(canvas, 0, 0); log.push([...ink.getImageData(0, 0, 1, 1).data].join("."));
}
log.push("done");
