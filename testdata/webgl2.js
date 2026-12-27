var log = [];
{
  const canvas = document.createElement("canvas"); canvas.width = canvas.height = 32;
  const gl = canvas.getContext("webgl2", { antialias: false, preserveDrawingBuffer: true, stencil: true });
  const head = "#version 300 es\nprecision highp float;precision highp int;precision highp sampler3D;precision highp sampler2DArray;precision highp sampler2DShadow;precision highp usampler2D;precision highp isampler2D;\n";
  const make = (vs, fs, captures, mode) => {
    const p = gl.createProgram();
    for (const [t, s] of [[gl.VERTEX_SHADER, vs], [gl.FRAGMENT_SHADER, fs]]) { const x = gl.createShader(t); gl.shaderSource(x, head + s); gl.compileShader(x); if (!gl.getShaderParameter(x, gl.COMPILE_STATUS)) log.push(gl.getShaderInfoLog(x)); gl.attachShader(p, x); }
    if (captures) gl.transformFeedbackVaryings(p, captures, mode);
    gl.linkProgram(p); if (!gl.getProgramParameter(p, gl.LINK_STATUS)) log.push("link " + gl.getProgramInfoLog(p));
    gl.useProgram(p);
    return p;
  };
  const buffer = (data, target = gl.ARRAY_BUFFER) => { const b = gl.createBuffer(); gl.bindBuffer(target, b); gl.bufferData(target, data, gl.STATIC_DRAW); return b; };
  const at = (all, x, y, w = 32) => [...all.slice((y * w + x) * 4, (y * w + x) * 4 + 4)];
  const show = (name, ...points) => {
    const all = new Uint8Array(4096); gl.readPixels(0, 0, 32, 32, gl.RGBA, gl.UNSIGNED_BYTE, all); let filled = 0;
    for (let i = 0; i < all.length; i += 4) if (all[i] || all[i + 1] || all[i + 2]) filled++;
    log.push(`${name} ${filled} ${points.map(([x, y]) => at(all, x, y).map((v) => Math.round(v / 5)).join(".")).join(" ")} e${gl.getError()}`);
  };
  const reset = () => { gl.clearColor(0, 0, 0, 1); gl.clear(gl.COLOR_BUFFER_BIT | gl.DEPTH_BUFFER_BIT | gl.STENCIL_BUFFER_BIT); };
  const vs = "out vec2 t;void main(){vec2 p=vec2(gl_VertexID&1,gl_VertexID>>1);t=p;gl_Position=vec4(p*2.-1.,0.,1.);}";
  const paint = (name, ...points) => { reset(); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); show(name, ...points); };
  const corners = [[4, 4], [28, 4], [4, 28], [28, 28]];
  log.push(gl instanceof WebGL2RenderingContext, gl.getParameter(gl.VERSION).slice(0, 9), canvas.getContext("webgl"));

  make(vs, "in vec2 t;out vec4 o;void main(){uvec2 p=uvec2(gl_FragCoord.xy);uint h=(p.x*73856093u)^(p.y*19349663u);h^=h>>13;int s=-(int(p.x)%5);o=vec4(float(h&255u)/255.,float(-s)/4.,float((p.x|p.y)&7u)/7.,1.);}");
  paint("hash", [3, 7], [30, 21], [13, 2]);
  make(vs, "in vec2 t;out vec4 o;const vec3 k[3]=vec3[](vec3(1,0,0),vec3(0,1,0),vec3(0,0,1));void main(){vec3 c=vec3(0.);switch(int(t.x*5.)){case 0:c=k[0];break;case 1:c=k[1];case 2:c+=k[2];break;case 3:discard;default:c=vec3(.5);}float a[]=float[2](.25,.75);o=vec4(c*a[int(t.y*2.)],1.);}");
  paint("switch", [2, 2], [8, 2], [15, 20], [22, 5], [30, 30]);
  make(vs, "in vec2 t;out vec4 o;void main(){mat3 m=mat3(2.,1.,0.,0.,3.,1.,1.,0.,1.);vec3 v=inverse(m)*vec3(t,1.);mat2x3 q=outerProduct(vec3(1.,2.,3.),t);o=vec4(v*.5+.5,1.)*vec4(determinant(m)/7.,1.,(transpose(q)*vec3(.1)).x,1.);}");
  paint("matrices", [5, 9], [28, 20]);
  make(vs, "in vec2 t;out vec4 o;void main(){uint a=packHalf2x16(t*3.),b=packUnorm2x16(t),c=packSnorm2x16(t-.5);o=vec4(unpackHalf2x16(a).x/3.,unpackUnorm2x16(b).y,unpackSnorm2x16(c).x+.5,trunc(t.x*3.)/3.+round(t.y*3.)*0.);if(isnan(o.x)||isinf(o.y))o=vec4(0);o.a=intBitsToFloat(floatBitsToInt(1.));}");
  paint("packing", [5, 9], [28, 20]);

  const flat = make("layout(location=2) in ivec2 a;layout(location=5) in vec2 p;flat out ivec2 n;void main(){n=a;gl_Position=vec4(p,0.,1.);}", "flat in ivec2 n;layout(location=0) out vec4 o;void main(){o=vec4(float(n.x)/10.,float(n.y+5)/10.,0.,1.);}");
  gl.bindVertexArray(gl.createVertexArray()); buffer(new Int16Array([1, 2, 3, 4, -5, -4, 9, 0])); gl.enableVertexAttribArray(2); gl.vertexAttribIPointer(2, 2, gl.SHORT, 0, 0);
  buffer(new Float32Array([-1, -1, 1, -1, -1, 1, 1, 1])); gl.enableVertexAttribArray(5); gl.vertexAttribPointer(5, 2, gl.FLOAT, false, 0, 0); paint("flat", [3, 3], [28, 28]); log.push(gl.getAttribLocation(flat, "a"));
  buffer(new Uint8Array([0, 1, 2, 255, 1, 3, 2]), gl.ELEMENT_ARRAY_BUFFER); reset(); gl.drawElements(gl.TRIANGLE_STRIP, 7, gl.UNSIGNED_BYTE, 0); show("restart", [3, 3], [28, 28]);
  gl.disableVertexAttribArray(2); gl.vertexAttribI4i(2, 7, -3, 0, 0); paint("constant ints", [3, 3]); gl.bindVertexArray(null);

  const blocks = make(vs, "struct L{vec3 c;float k;};layout(std140) uniform B{float a;vec2 b;L l[2];mat3 m;float f[3];};layout(std140) uniform C{ivec4 i;layout(row_major) mat2 r;} c;in vec2 t;out vec4 o;void main(){vec3 s=l[0].c*l[0].k+l[1].c*l[1].k;o=vec4(s+m*vec3(a,b),1.)*f[int(t.x*3.)]+vec4(c.r*vec2(0.,.2),float(c.i.w),0.);}");
  const names = ["a", "b", "l[0].c", "l[1].k", "m", "f", "C.i", "C.r"], ids = gl.getUniformIndices(blocks, names);
  log.push([gl.UNIFORM_OFFSET, gl.UNIFORM_ARRAY_STRIDE, gl.UNIFORM_MATRIX_STRIDE, gl.UNIFORM_IS_ROW_MAJOR, gl.UNIFORM_SIZE].map((n) => [...gl.getActiveUniforms(blocks, ids, n)].join()).join(" "));
  const B = gl.getUniformBlockIndex(blocks, "B"), C = gl.getUniformBlockIndex(blocks, "C"); log.push([B, C].map((i) => gl.getActiveUniformBlockParameter(blocks, i, gl.UNIFORM_BLOCK_DATA_SIZE)).join(), gl.getActiveUniformBlockName(blocks, C));
  const data = new Float32Array(256); data.set([0.1, 0, 0.2, 0.3]); data.set([1, 0, 0, 0.5, 0, 1, 0, 0.25], 4); data.set([1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0], 12); data.set([1, 0, 0, 0, 0.5, 0, 0, 0, 2], 24); data.set([0, 1, 0, 0, 0, 0], 68); new Int32Array(data.buffer)[67] = 0;
  const u = buffer(data, gl.UNIFORM_BUFFER); gl.uniformBlockBinding(blocks, B, 3); gl.uniformBlockBinding(blocks, C, 1); gl.bindBufferRange(gl.UNIFORM_BUFFER, 3, u, 0, 256); gl.bindBufferRange(gl.UNIFORM_BUFFER, 1, u, 256, 256); paint("blocks", [3, 3], [16, 3], [29, 3]);

  const texture = (target, filter = gl.NEAREST) => { const t = gl.createTexture(); gl.bindTexture(target, t); for (const n of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(target, n, filter); for (const n of [gl.TEXTURE_WRAP_S, gl.TEXTURE_WRAP_T, gl.TEXTURE_WRAP_R]) gl.texParameteri(target, n, gl.CLAMP_TO_EDGE); return t; };
  const bytes = (n, f) => Uint8Array.from({ length: n }, (_, i) => f(i));
  make(vs, "uniform sampler3D s;in vec2 t;out vec4 o;void main(){o=texture(s,vec3(t,t.x));}"); texture(gl.TEXTURE_3D, gl.LINEAR); gl.texImage3D(gl.TEXTURE_3D, 0, gl.RGBA8, 2, 2, 2, 0, gl.RGBA, gl.UNSIGNED_BYTE, bytes(32, (i) => (i * 53) % 256)); paint("volume", ...corners, [16, 16]);
  make(vs, "uniform sampler2DArray s;in vec2 t;out vec4 o;void main(){o=texture(s,vec3(t,floor(t.x*3.)))+vec4(0,0,textureSize(s,0).z,0)*.1;}"); texture(gl.TEXTURE_2D_ARRAY); gl.texStorage3D(gl.TEXTURE_2D_ARRAY, 1, gl.RG8, 1, 1, 3); gl.pixelStorei(gl.UNPACK_ALIGNMENT, 1); gl.texSubImage3D(gl.TEXTURE_2D_ARRAY, 0, 0, 0, 1, 1, 1, 2, gl.RG, gl.UNSIGNED_BYTE, new Uint8Array([200, 100, 50, 250])); paint("layers", [3, 3], [16, 3], [29, 3]);
  make(vs, "uniform usampler2D s;in vec2 t;out vec4 o;void main(){uvec4 v=texelFetch(s,ivec2(t*2.),0);o=vec4(float(v.r)/70000.,float(v.g)/9.,float(v.a),1.);}"); texture(gl.TEXTURE_2D); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RG32UI, 2, 2, 0, gl.RG_INTEGER, gl.UNSIGNED_INT, new Uint32Array([70000, 1, 35000, 2, 7000, 3, 0, 4])); paint("unsigned", ...corners);
  make(vs, "uniform sampler2D s;in vec2 t;out vec4 o;void main(){o=textureLod(s,t,0.)*vec4(.1,1,1,1)+textureOffset(s,t,ivec2(1,0))*.02;}");
  const kinds = [[gl.RGBA16F, gl.RGBA, gl.HALF_FLOAT, new Uint16Array([0x3c00, 0x3800, 0, 0x3c00, 0x4900, 0, 0x3400, 0x3c00])], [gl.R32F, gl.RED, gl.FLOAT, new Float32Array([2.5, 7])], [gl.R11F_G11F_B10F, gl.RGB, gl.FLOAT, new Float32Array([4, 0.5, 0.25, 8, 0.1, 1])], [gl.RGB9_E5, gl.RGB, gl.UNSIGNED_INT_5_9_9_9_REV, new Uint32Array([0x81234567, 0x79abcdef])], [gl.SRGB8_ALPHA8, gl.RGBA, gl.UNSIGNED_BYTE, new Uint8Array([200, 128, 60, 128, 255, 10, 90, 255])], [gl.RGB10_A2, gl.RGBA, gl.UNSIGNED_INT_2_10_10_10_REV, new Uint32Array([0xffe00200, 0x400ffc00])], [gl.RGBA8_SNORM, gl.RGBA, gl.BYTE, new Int8Array([127, 64, -20, 127, 0, 100, 127, 60])]];
  for (const [i, f, t, d] of kinds) { texture(gl.TEXTURE_2D); gl.texImage2D(gl.TEXTURE_2D, 0, i, 2, 1, 0, f, t, d); paint("format " + i.toString(16), [4, 4], [28, 4]); }
  texture(gl.TEXTURE_2D); gl.pixelStorei(gl.UNPACK_ROW_LENGTH, 4); gl.pixelStorei(gl.UNPACK_SKIP_PIXELS, 1); gl.pixelStorei(gl.UNPACK_SKIP_ROWS, 1); gl.texImage2D(gl.TEXTURE_2D, 0, gl.R8, 2, 2, 0, gl.RED, gl.UNSIGNED_BYTE, bytes(20, (i) => i * 12), 2); for (const n of [gl.UNPACK_ROW_LENGTH, gl.UNPACK_SKIP_PIXELS, gl.UNPACK_SKIP_ROWS]) gl.pixelStorei(n, 0); paint("skipped", ...corners);
  buffer(new Uint8Array([9, 9, 9, 9, 250, 100, 50, 255]), gl.PIXEL_UNPACK_BUFFER); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 1, 1, 0, gl.RGBA, gl.UNSIGNED_BYTE, 4); gl.bindBuffer(gl.PIXEL_UNPACK_BUFFER, null); paint("from buffer", [4, 4]);
  const odd = texture(gl.TEXTURE_2D); gl.texImage2D(gl.TEXTURE_2D, 0, gl.RGBA, 3, 3, 0, gl.RGBA, gl.UNSIGNED_BYTE, bytes(36, (i) => (i * 37) % 256)); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_WRAP_S, gl.REPEAT); paint("odd size", ...corners);
  const sampler = gl.createSampler(); gl.samplerParameteri(sampler, gl.TEXTURE_MIN_FILTER, gl.LINEAR); gl.samplerParameteri(sampler, gl.TEXTURE_WRAP_S, gl.CLAMP_TO_EDGE); gl.bindSampler(0, sampler); paint("sampler", ...corners); gl.bindSampler(0, null);
  make(vs, "uniform sampler2D s;in vec2 t;out vec4 o;void main(){o=textureLod(s,t,t.x*4.)+textureGrad(s,t,vec2(.5,0),vec2(0,.5))*.1;}"); texture(gl.TEXTURE_2D); gl.texStorage2D(gl.TEXTURE_2D, 4, gl.RGBA8, 8, 8); [[255, 0, 0], [0, 255, 0], [0, 0, 255], [255, 255, 0]].forEach((c, l) => gl.texSubImage2D(gl.TEXTURE_2D, l, 0, 0, 8 >> l, 8 >> l, gl.RGBA, gl.UNSIGNED_BYTE, bytes((64 >> (2 * l)) * 4, (i) => [...c, 255][i % 4]))); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MIN_FILTER, gl.NEAREST_MIPMAP_NEAREST); paint("levels", [1, 1], [8, 1], [16, 1], [30, 1]); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_BASE_LEVEL, 1); gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_MAX_LEVEL, 2); paint("base level", [1, 1], [16, 1], [30, 1]);

  const target = (internal, format, type, size = 8) => { const t = texture(gl.TEXTURE_2D); gl.texImage2D(gl.TEXTURE_2D, 0, internal, size, size, 0, format, type, null); return t; };
  const several = gl.createFramebuffer(), one = target(gl.RGBA8, gl.RGBA, gl.UNSIGNED_BYTE), two = target(gl.RGBA32I, gl.RGBA_INTEGER, gl.INT), three = target(gl.RG8, gl.RG, gl.UNSIGNED_BYTE); gl.bindFramebuffer(gl.FRAMEBUFFER, several); [one, two, three].forEach((t, i) => gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0 + i, gl.TEXTURE_2D, t, 0)); gl.drawBuffers([gl.COLOR_ATTACHMENT0, gl.COLOR_ATTACHMENT1, gl.COLOR_ATTACHMENT2]);
  log.push("status " + (gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE)); gl.viewport(0, 0, 8, 8);
  make(vs, "in vec2 t;layout(location=1) out ivec4 b;layout(location=0) out vec4 a;layout(location=2) out vec4 c;void main(){a=vec4(t,0,1);b=ivec4(gl_FragCoord.xy,-7,1<<20);c=vec4(1,.5,1,1);}"); gl.clearBufferiv(gl.COLOR, 1, new Int32Array(4)); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4);
  const small = new Uint8Array(256), whole = new Int32Array(256); gl.readPixels(0, 0, 8, 8, gl.RGBA, gl.UNSIGNED_BYTE, small); gl.readBuffer(gl.COLOR_ATTACHMENT1); gl.readPixels(0, 0, 8, 8, gl.RGBA_INTEGER, gl.INT, whole); log.push(at(small, 5, 2, 8).map((v) => Math.round(v / 5)).join(), at(whole, 5, 2, 8).join()); gl.readBuffer(gl.COLOR_ATTACHMENT2); gl.readPixels(0, 0, 8, 8, gl.RGBA, gl.UNSIGNED_BYTE, small); log.push(at(small, 1, 1, 8).map((v) => Math.round(v / 5)).join(), gl.getError());
  gl.readBuffer(gl.COLOR_ATTACHMENT0); gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null); reset(); gl.blitFramebuffer(0, 0, 8, 8, 24, 0, 8, 16, gl.COLOR_BUFFER_BIT, gl.NEAREST); gl.bindFramebuffer(gl.FRAMEBUFFER, null); show("blit", [9, 1], [22, 14], [7, 1]);
  log.push(!!gl.getExtension("EXT_color_buffer_float")); gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer()); const float = target(gl.RGBA16F, gl.RGBA, gl.HALF_FLOAT); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, float, 0); make(vs, "in vec2 t;out vec4 o;void main(){o=vec4(-2.,t.x*8.,100.,.5);}"); gl.clearColor(0, 0, 0, 0); gl.clear(gl.COLOR_BUFFER_BIT); gl.enable(gl.BLEND); gl.blendFunc(gl.ONE, gl.ONE); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); gl.blendEquation(gl.MAX); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); gl.disable(gl.BLEND); gl.blendEquation(gl.FUNC_ADD);
  const floats = new Float32Array(256); gl.readPixels(0, 0, 8, 8, gl.RGBA, gl.FLOAT, floats); log.push("float " + at(floats, 3, 3, 8).join() + " " + gl.getError());
  gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer()); const encoded = target(gl.SRGB8_ALPHA8, gl.RGBA, gl.UNSIGNED_BYTE); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.TEXTURE_2D, encoded, 0); make(vs, "in vec2 t;out vec4 o;void main(){o=vec4(.5,.1,.01,.5);}"); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); gl.readPixels(0, 0, 8, 8, gl.RGBA, gl.UNSIGNED_BYTE, small); log.push("srgb " + at(small, 3, 3, 8).map((v) => Math.round(v / 5)).join());

  const shadow = texture(gl.TEXTURE_2D); gl.texImage2D(gl.TEXTURE_2D, 0, gl.DEPTH_COMPONENT24, 8, 8, 0, gl.DEPTH_COMPONENT, gl.UNSIGNED_INT, null); gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer()); gl.framebufferTexture2D(gl.FRAMEBUFFER, gl.DEPTH_ATTACHMENT, gl.TEXTURE_2D, shadow, 0); gl.drawBuffers([gl.NONE]); log.push("depth only " + (gl.checkFramebufferStatus(gl.FRAMEBUFFER) === gl.FRAMEBUFFER_COMPLETE));
  make(vs, "in vec2 t;out vec4 o;void main(){gl_FragDepth=t.x*t.y;o=vec4(1.);}"); gl.enable(gl.DEPTH_TEST); gl.clear(gl.DEPTH_BUFFER_BIT); gl.drawArrays(gl.TRIANGLE_STRIP, 0, 4); gl.bindFramebuffer(gl.FRAMEBUFFER, null); gl.disable(gl.DEPTH_TEST); gl.viewport(0, 0, 32, 32);
  make(vs, "uniform sampler2D s;in vec2 t;out vec4 o;void main(){o=vec4(texture(s,t).rrr,1.);}"); paint("depth read", ...corners);
  gl.texParameteri(gl.TEXTURE_2D, gl.TEXTURE_COMPARE_MODE, gl.COMPARE_REF_TO_TEXTURE); for (const n of [gl.TEXTURE_MIN_FILTER, gl.TEXTURE_MAG_FILTER]) gl.texParameteri(gl.TEXTURE_2D, n, gl.LINEAR); make(vs, "uniform sampler2DShadow s;in vec2 t;out vec4 o;void main(){o=vec4(texture(s,vec3(t,.3)),textureProj(s,vec4(t*2.,1.,2.)),0,1);}"); paint("shadow", ...corners, [17, 17], [20, 16]);

  gl.bindFramebuffer(gl.FRAMEBUFFER, gl.createFramebuffer()); const r = gl.createRenderbuffer(); gl.bindRenderbuffer(gl.RENDERBUFFER, r); gl.renderbufferStorageMultisample(gl.RENDERBUFFER, 4, gl.RGBA8, 32, 32); gl.framebufferRenderbuffer(gl.FRAMEBUFFER, gl.COLOR_ATTACHMENT0, gl.RENDERBUFFER, r); log.push("samples " + gl.getRenderbufferParameter(gl.RENDERBUFFER, gl.RENDERBUFFER_SAMPLES)); gl.clearBufferfv(gl.COLOR, 0, [0.2, 0.4, 0.6, 1]); gl.bindFramebuffer(gl.DRAW_FRAMEBUFFER, null); gl.blitFramebuffer(0, 0, 32, 32, 0, 0, 32, 32, gl.COLOR_BUFFER_BIT, gl.NEAREST); gl.bindFramebuffer(gl.FRAMEBUFFER, null); show("resolve", [5, 5]);

  const feed = make("in vec2 p;out vec3 a;flat out int b;void main(){a=vec3(p*2.,gl_InstanceID);b=gl_VertexID*3;gl_Position=vec4(0);gl_PointSize=1.;}", "out vec4 o;void main(){o=vec4(1);}", ["a", "b"], gl.INTERLEAVED_ATTRIBS); buffer(new Float32Array([1, 2, 3, 4, 5, 6])); gl.enableVertexAttribArray(gl.getAttribLocation(feed, "p")); gl.vertexAttribPointer(gl.getAttribLocation(feed, "p"), 2, gl.FLOAT, false, 0, 0);
  const out = gl.createBuffer(); gl.bindBuffer(gl.TRANSFORM_FEEDBACK_BUFFER, out); gl.bufferData(gl.TRANSFORM_FEEDBACK_BUFFER, 128, gl.STREAM_READ); gl.bindBufferBase(gl.TRANSFORM_FEEDBACK_BUFFER, 0, out); gl.enable(gl.RASTERIZER_DISCARD); const q = gl.createQuery(); gl.beginQuery(gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN, q); gl.beginTransformFeedback(gl.POINTS); gl.drawArraysInstanced(gl.POINTS, 0, 3, 2); gl.endTransformFeedback(); gl.endQuery(gl.TRANSFORM_FEEDBACK_PRIMITIVES_WRITTEN); gl.disable(gl.RASTERIZER_DISCARD);
  const got = new Float32Array(24); gl.getBufferSubData(gl.TRANSFORM_FEEDBACK_BUFFER, 0, got); const ints = new Int32Array(got.buffer); log.push("feedback " + [...got].map((v, i) => (i % 4 === 3 ? ints[i] : v)).join() + " e" + gl.getError(), gl.getTransformFeedbackVarying(feed, 1).name + gl.getProgramParameter(feed, gl.TRANSFORM_FEEDBACK_VARYINGS)); gl.bindBufferBase(gl.TRANSFORM_FEEDBACK_BUFFER, 0, null);
  gl.disableVertexAttribArray(gl.getAttribLocation(feed, "p"));

  const m = make(vs, "uniform mat2x3 m;uniform uvec2 n;uniform int i[2];uniform bvec2 b;in vec2 t;out vec4 o;void main(){o=vec4(m*vec2(1.,2.),1.)+vec4(vec2(n),i[1],0)*.01+vec4(b,0,0)*.1;}"); gl.uniformMatrix2x3fv(gl.getUniformLocation(m, "m"), true, [0.1, 0.2, 0.3, 0.1, 0, 0.2]); gl.uniform2ui(gl.getUniformLocation(m, "n"), 4, 5); gl.uniform1iv(gl.getUniformLocation(m, "i"), new Int32Array([9, 9, 6]), 1); gl.uniform1iv(gl.getUniformLocation(m, "i[1]"), [7]); gl.uniform2i(gl.getUniformLocation(m, "b"), 0, 3); paint("uniforms", [5, 5]);
  log.push([gl.getUniform(m, gl.getUniformLocation(m, "n")).constructor.name, gl.getUniform(m, gl.getUniformLocation(m, "i[0]")), gl.getUniform(m, gl.getUniformLocation(m, "b")).join()].join(" ")); gl.uniform2i(gl.getUniformLocation(m, "n"), 1, 1); log.push("mismatch " + gl.getError());
  const copy = buffer(new Uint8Array([1, 2, 3, 4, 5, 6, 7, 8]), gl.COPY_READ_BUFFER); gl.copyBufferSubData(gl.COPY_READ_BUFFER, gl.COPY_READ_BUFFER, 0, 4, 4); const copied = new Uint8Array(8); gl.getBufferSubData(gl.COPY_READ_BUFFER, 0, copied); log.push(copied.join());
  const sync = gl.fenceSync(gl.SYNC_GPU_COMMANDS_COMPLETE, 0); log.push(gl.isSync(sync), gl.getParameter(gl.MAX_SAMPLES) >= 4, gl.getError());
}
log.push("done");
