// Vertex shader

struct CameraUniform {
    view_proj: mat4x4<f32>,
    camera_pos: vec3<f32>,
    background_mode: f32,
    camera_forward: vec3<f32>,
    fovy: f32,
    camera_right: vec3<f32>,
    elapsed_seconds: f32,
    camera_up: vec3<f32>,
    _padding4: f32,
    show_stars: f32,
    show_grid: f32,
    show_help: f32,
    aspect_ratio: f32,
    render_width: f32,
    render_height: f32,
    output_gamma: f32,
    show_disk: f32,
};
@group(0) @binding(0)
var<uniform> camera: CameraUniform;

struct BlackHoleUniform {
    position: vec3<f32>,
    isco: f32,
    mass: f32,
    spin: f32,
    ray_steps: f32,
    horizon: f32,
};
@group(1) @binding(0)
var<uniform> black_hole: BlackHoleUniform;

@group(2) @binding(0)
var t_sky: texture_2d<f32>;
@group(2) @binding(1)
var s_sky: sampler;

struct VertexInput {
    @location(0) position: vec3<f32>,
    @location(1) tex_coords: vec2<f32>,
}

struct VertexOutput {
    @builtin(position) clip_position: vec4<f32>,
    @location(0) tex_coords: vec2<f32>,
    @location(1) world_pos: vec3<f32>,
};

@vertex
fn vs_main(model: VertexInput) -> VertexOutput {
    var out: VertexOutput;
    out.tex_coords = model.tex_coords;
    out.world_pos = model.position;
    // Pass through clip position directly for full-screen quad
    out.clip_position = vec4<f32>(model.position, 1.0);
    return out;
}

// Kerr null geodesics in Mino time, G = c = M = 1. xyz is the unit
// radial vector in a frame rotating with the radial part of dphi/dlambda;
// w is inverse Boyer-Lindquist radius. No polar or turning-point divisions.
struct Orbit {
    angular: f32, // Lz^2 + Q
    ae2: f32,     // (a E)^2
    carter: f32,  // Q + (Lz - a E)^2
    a2q: f32,
}

fn acceleration(p: vec4<f32>, orbit: Orbit) -> vec4<f32> {
    let u = p.w;
    let polar = orbit.ae2 * p.y;
    let angular = vec3<f32>(0.0, polar, 0.0) - (orbit.angular + 2.0 * polar * p.y) * p.xyz;
    // Half the derivative of (du/dlambda)^2.
    let radial = u * (orbit.ae2 - orbit.angular + u * (3.0 * orbit.carter - 2.0 * orbit.a2q * u));
    return vec4<f32>(angular, radial);
}

fn dragging(u: f32, a: f32, energy: f32, lz: f32) -> f32 {
    return a * u * (2.0 * energy - a * lz * u) / (1.0 - 2.0 * u + a * a * u * u);
}

// Novikov-Thorne zero-torque flux integral in x = sqrt(r/M).
// Factor the repeated root at extremal spin to avoid cancellation.
fn flux_kernel(x: f32, spin: f32) -> f32 {
    let d = x - 1.0;
    let h = 1.0 - spin;
    return (d*d*d*(x + 3.0) - h*(8.0*x - 6.0 + 3.0*h))
        / (x * (d*d*(x + 2.0) - 2.0*h));
}

fn disk_sample(r: f32, energy: f32, lz: f32, angle: f32, height: f32, path: f32, footprint: f32) -> vec4<f32> {
    let spin = black_hole.spin;
    let x = sqrt(r);
    let width = x - sqrt(black_hole.isco);
    // Three-point Gauss-Legendre quadrature, evaluated only on a surface hit.
    let center = x - 0.5 * width;
    let dx = 0.387298335 * width;
    let integral = width / 18.0 * (8.0 * flux_kernel(center, spin)
        + 5.0 * (flux_kernel(center - dx, spin) + flux_kernel(center + dx, spin)));
    let circular = (x - 1.0)*(x - 1.0)*(x + 2.0) - 2.0*(1.0 - spin);
    let flux = max(0.0, integral / (r*r*circular));

    // Observer energy is unity; physical photon angular momentum is -lz.
    // I_nu / nu^3 is invariant, so shift the Planck temperature directly.
    let shift = sqrt(x*r*circular) / max(1e-6, (x*r + spin)*energy + lz);
    // Advect knots on adjacent orbits so shear can't wind them into subpixel noise.
    let ring = floor(r);
    let outer = ring + 1.0;
    let clock = 14.0 * camera.elapsed_seconds;
    let phase = angle - clock / (ring * sqrt(ring) + spin);
    let next_phase = angle - clock / (outer * sqrt(outer) + spin);
    let waves = mix(
        sin(vec3<f32>(4.0, 11.0, 2.0) * phase + vec3<f32>(2.3, 5.1, 1.7) * ring),
        sin(vec3<f32>(4.0, 11.0, 2.0) * next_phase + vec3<f32>(2.3, 5.1, 1.7) * outer),
        smoothstep(0.0, 1.0, fract(r)));
    // Narrow, coherent ridges. Fade to their mean on long grazing samples
    // rather than supersampling or letting unresolved stripes flicker.
    let ridge = 0.5 + 0.5 * sin(15.0 * r + 1.4 * waves.x + 0.55 * waves.y);
    // Blend the sharp filament with a wider shoulder of light. Filter
    // unresolved bands across both the ray segment and the projected pixel.
    let pixel = r * 2.0 * tan(radians(camera.fovy) * 0.5) / camera.render_height;
    let blur = smoothstep(0.06, 0.30, max(footprint, pixel * 3.0));
    let flow = mix(ridge * ridge, 0.375, blur);
    let shoulder = mix(ridge, 0.5, blur);
    let knot = smoothstep(-0.25, 0.85, waves.x + 0.48 * waves.y);
    let z = abs(height - 0.22 * waves.z - 0.09 * waves.y);
    let core = 1.0 - smoothstep(0.0, 0.20 + 0.45 * knot, z);
    let halo = 1.0 - smoothstep(0.0, 1.0, abs(height));
    let haze = halo * (0.22 + 0.24 * shoulder);
    let taper = smoothstep(black_hole.isco, black_hole.isco + 0.8, r)
        * (1.0 - smoothstep(11.0, 24.0, r));
    let density = taper * (haze + core * (0.45 + 2.4 * knot) * (0.65 + 0.85 * flow));
    let opacity = 1.0 - exp(-path * density);
    let heat = sqrt(sqrt(flux)) * shift;
    let glow = heat * (3.2 + 5.0 * flow + 2.0 * shoulder + 2.5 * knot) * (0.75 + 0.25 * core);
    let warm = vec3<f32>(1.65 * glow, 0.38 * glow * glow, 0.045 * glow * glow * glow);
    return vec4<f32>(warm * opacity, opacity);
}

fn trace_ray(start_pos: vec3<f32>, dir: vec3<f32>, mass: f32, max_steps: i32) -> vec3<f32> {
    let offset = start_pos - black_hole.position;
    let r = length(offset) / mass;
    if (r <= black_hole.horizon) {
        return vec3<f32>(0.0);
    }

    // Launch in a locally nonrotating observer's orthonormal frame.
    // Backward tracing reverses the sign of the time-azimuth coupling.
    let a = -black_hole.spin;
    let a2 = a * a;
    let n = normalize(offset);
    let east = vec3<f32>(n.z, 0.0, -n.x);
    let sin2 = dot(east, east);
    let sigma = r * r + a2 * n.y * n.y;
    let delta = r * r - 2.0 * r + a2;
    let area = (r * r + a2) * (r * r + a2) - a2 * delta * sin2;
    let rho = sqrt(area / sigma);
    let lz = rho * dot(dir, east);
    let energy = sqrt(delta) / rho + 2.0 * a * r * lz / area;
    let radial = dot(dir, n);
    let tangent = sqrt(sigma) * (dir - radial * n)
        + east * ((rho - sqrt(sigma)) * dot(dir, east) / max(sin2, 1e-12));
    let ae = a * energy;
    let angular = dot(tangent, tangent) - ae * ae * n.y * n.y;
    let carter = angular + ae * ae - 2.0 * ae * lz;
    let orbit = Orbit(angular, ae * ae, carter, a2 * (angular - lz * lz));

    var p = vec4<f32>(n, 1.0 / r);
    var v = vec4<f32>(tangent, -radial * sqrt(delta * sigma) / (r * r));
    var phi = 0.0;
    var drag = dragging(p.w, a, energy, lz);
    let horizon_u = 1.0 / black_hole.horizon;
    var light = vec3<f32>(0.0);
    var transmission = 1.0;
    // Bound angular travel per step. Only near-critical orbits need many steps.
    let step = clamp(3.0 * inverseSqrt(f32(max_steps)), 0.095, 0.3)
        * inverseSqrt(max(angular + ae * ae, 4.0));

    for (var i = 0; i < max_steps; i++) {
        // Fourth-order Runge-Kutta-Nystrom for position-only forces.
        let k1 = acceleration(p, orbit);
        let mid = p + (0.5 * step) * v + (0.125 * step * step) * k1;
        let k2 = acceleration(mid, orbit);
        let end = p + step * v + (0.5 * step * step) * k2;
        let k3 = acceleration(end, orbit);
        let next = p + step * v + (step * step / 6.0) * (k1 + 2.0 * k2);
        // Clip each geodesic segment to the flared atmosphere (y = cos theta).
        // Integrate front to back, retaining the sky and subsequent lensed passes.
        let thickness = 0.029;
        if (camera.show_disk > 0.5 && min(p.y, next.y) < thickness
            && max(p.y, next.y) > -thickness && max(p.w, next.w) > 1.0 / 24.0) {
            let dy = next.y - p.y;
            var lo = 0.0;
            var hi = 1.0;
            if (abs(dy) > 1e-7) {
                let center = -p.y / dy;
                let extent = thickness / abs(dy);
                lo = max(lo, center - extent);
                hi = min(hi, center + extent);
            }
            // Near-radial rays can span the entire disk in one angular
            // step. Clip to the radial shell before allocating samples.
            let du = next.w - p.w;
            if (abs(du) > 1e-6) {
                let outer = (1.0 / 24.0 - p.w) / du;
                let inner = (1.0 / black_hole.isco - p.w) / du;
                lo = max(lo, min(outer, inner));
                hi = min(hi, max(outer, inner));
            }
            if (hi > lo) {
                // Resolve distance in M, not inverse radius: the outer disk
                // otherwise gets the fewest samples despite its long sight lines.
                let r0 = 1.0 / mix(p.w, next.w, lo);
                let r1 = 1.0 / mix(p.w, next.w, hi);
                let span = abs(r1 - r0);
                let samples = i32(clamp(ceil(span * 2.0), 3.0, 10.0));
                let footprint = span / f32(samples);
                let stride = (hi - lo) / f32(samples);
                for (var j = 0; j < samples; j++) {
                    // Uniform spacing in radius with the matching path Jacobian.
                    let fraction = (f32(j) + 0.5) / f32(samples);
                    let sample_r = mix(r0, r1, fraction);
                    let t = mix(lo, hi, fraction * r1 / sample_r);
                    let hit = mix(p, next, t) - 0.5 * step * step * t * (1.0 - t) * k2;
                    if (hit.w > 1.0 / 24.0 && hit.w < 1.0 / black_hole.isco) {
                        let radius = 1.0 / hit.w;
                        let angle = atan2(hit.x, hit.z) + phi
                            + 0.5 * step * t * (drag + dragging(hit.w, a, energy, lz));
                        // Mino time to approximate path length in local scale heights.
                        let path = step * stride * radius / thickness * (r0 * r1 / (sample_r * sample_r));
                        let gas = disk_sample(radius, energy, lz, angle, hit.y / thickness, path, footprint);
                        light += transmission * gas.rgb;
                        transmission *= 1.0 - gas.a;
                        if (transmission < 0.01) {
                            return light;
                        }
                    }
                }
            }
        }
        if (next.w >= horizon_u) {
            return light;
        }
        if (next.w <= 0.0) {
            // Locate infinity within the last step by cubic Hermite interpolation.
            let dv = (step / 6.0) * (k1 + 4.0 * k2 + k3);
            let b = 3.0 * (next - p) - step * (3.0 * v + dv);
            let c = next - p - step * v - b;
            var t = p.w / (p.w - next.w);
            let residual = p.w + t * (step * v.w + t * (b.w + t * c.w));
            t -= residual / (step * v.w + t * (2.0 * b.w + 3.0 * t * c.w));
            let sky = normalize(p.xyz + t * (step * v.xyz + t * (b.xyz + t * c.xyz)));
            let half_t = 0.5 * t;
            let u = p.w + half_t * (step * v.w + half_t * (b.w + half_t * c.w));
            phi += (step * t / 6.0) * (drag + 4.0 * dragging(u, a, energy, lz));
            let s = sin(phi);
            let co = cos(phi);
            return light + transmission * sample_environment(vec3<f32>(co * sky.x + s * sky.z, sky.y, co * sky.z - s * sky.x));
        }
        let next_drag = dragging(next.w, a, energy, lz);
        phi += (step / 6.0) * (drag + 4.0 * dragging(mid.w, a, energy, lz) + next_drag);
        drag = next_drag;
        v += (step / 6.0) * (k1 + 4.0 * k2 + k3);
        p = next;
    }
    // Unresolved photon-ring rays have not reached the sky.
    return light;
}

// Sample environment (stars, etc.) based on ray direction
fn sample_environment(dir: vec3<f32>) -> vec3<f32> {
    // Convert direction to spherical coordinates for equirectangular mapping.
    // The horizontal texture coordinate (u) is flipped to correctly map the panoramic skybox.
    let uv = vec2<f32>(
        1.0 - (atan2(dir.x, dir.z) / (2.0 * 3.14159) + 0.5),
        acos(clamp(dir.y, -1.0, 1.0)) / 3.14159
    );

    var color = vec3<f32>(0.0);

    if (camera.show_stars > 0.5) {
        if (camera.background_mode < 0.5) {
            // Mode 0: Skybox texture
            color = textureSampleLevel(t_sky, s_sky, uv, 0.0).rgb;
        } else {
            // Mode 1: Procedural stars
            let star_density = 2000.0; // Lower density for "bigger" stars
            let star_coords = floor(uv * star_density);
            let star_hash_base = dot(star_coords, vec2<f32>(12.9898, 78.233));
            let star_hash = fract(sin(star_hash_base) * 43758.5453);
            
            if (star_hash > 0.998) { // Adjusted threshold for lower density
                // Glittery, colorful stars
                let star_color_hash = fract(sin(star_hash_base * 0.5) * 43758.5453);
                let star_color = vec3<f32>(
                    0.6 + 0.4 * sin(star_color_hash * 6.2831), 
                    0.6 + 0.4 * sin(star_color_hash * 6.2831 + 2.0), 
                    0.6 + 0.4 * sin(star_color_hash * 6.2831 + 4.0)
                );
                let brightness = 0.8 + 0.2 * fract(star_hash * 100.0);
                color = star_color * brightness;
            } else if (star_hash > 0.99) { // Adjusted threshold for lower density
                // Dimmer, background stars
                color = vec3<f32>(0.4, 0.4, 0.6);
            } else {
                // Dark sky background with a slight hue
                color = vec3<f32>(0.02, 0.02, 0.05);
            }
        }
    } else {
        // Mode 2: No background (solid gradient)
        let gradient = 0.3 * (1.0 - abs(dir.y));
        color = vec3<f32>(gradient * 0.2, gradient * 0.3, gradient * 0.6);
    }
    
    // Add lat/long grid lines if enabled
    if (camera.show_grid > 0.5) {
        let grid_density = 20.0; // Number of grid lines around sphere
        let lat_lines = abs(fract(uv.y * grid_density) - 0.5);
        let lon_lines = abs(fract(uv.x * grid_density) - 0.5);
        
        let grid_thickness = 0.02;
        if (lat_lines < grid_thickness || lon_lines < grid_thickness) {
            // Grid line color (bright cyan for visibility)
            color = mix(color, vec3<f32>(0.0, 1.0, 1.0), 0.7);
        }
        
        // Add brighter lines for major coordinates (every 4th line)
        let major_lat = abs(fract(uv.y * grid_density / 4.0) - 0.5);
        let major_lon = abs(fract(uv.x * grid_density / 4.0) - 0.5);
        
        if (major_lat < grid_thickness || major_lon < grid_thickness) {
            color = mix(color, vec3<f32>(1.0, 1.0, 0.0), 0.8); // Bright yellow
        }
    }
    
    return color;
}

// Fragment shader with ray tracing

@fragment
fn fs_main(in: VertexOutput) -> @location(0) vec4<f32> {
    let screen_pos = (in.tex_coords - 0.5) * 2.0;
    
    // Use matrix-based ray generation like reference shader
    let fov_scale = tan(camera.fovy * 0.5 * 0.017453292);
    
    // Create camera rotation matrix from basis vectors
    let camera_rotation = mat3x3<f32>(
        camera.camera_right,
        camera.camera_up, 
        camera.camera_forward
    );
    
    // Generate ray direction using matrix multiplication
    let ray_dir_camera = vec3<f32>(
        screen_pos.x * camera.aspect_ratio * fov_scale,
        screen_pos.y * fov_scale,
        -1.0
    );
    
    let ray_dir = normalize(camera_rotation * ray_dir_camera);
    
    var color = trace_ray(camera.camera_pos, ray_dir, black_hole.mass, i32(black_hole.ray_steps));
    if (camera.output_gamma > 0.5) {
        color = pow(max(color, vec3<f32>(0.0)), vec3<f32>(1.0 / 2.2));
    }

    return vec4<f32>(color, 1.0);
}
