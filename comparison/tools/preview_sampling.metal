// Isolated navigation study. No scene API or FINAL pipeline uses these entry points.
#define MB3D_METAL_NATIVE_FLOAT 1
#include "src/render/native_metal/general_geometry.metal.h"
#include "src/render/native_metal/primary_inside_bridge.metal.h"
using namespace metal;
using namespace mb3d_native;

kernel void exact_arithmetic_profile(device uint* p [[buffer(0)]]) {
    p[0]=2; p[1]=4; p[2]=32;
}

// A sample is a world position plus headlight intensity. Negative intensity means sky.
// The cache contains measured points only, never interpolated or copied pixels.
struct Point { float4 value; };
inline uint pointIndex(uint2 p,uint width) { return p.y*width+p.x; }
inline float3 vector3(thread const float* p) { return float3(p[0],p[1],p[2]); }

// Project onto the start plane of the new angular/planar camera. Solve the
// inverse of camera_ray using its actual axis tables, including the pixel offset.
// Quantized distance resolves visibility. A tie takes the lower source index.
kernel void history(device const Point* source [[buffer(0)]],
    device atomic_uint* winners [[buffer(1)]],constant mb3d_camera::Params& cam [[buffer(2)]],
    device const mb3d_camera::Axis* cols [[buffer(3)]],device const mb3d_camera::Axis* rows [[buffer(4)]],
    uint i [[thread_position_in_grid]]) {
    float4 v=source[i].value;
    if(v.w<0) return;
    float3 q=v.xyz-float3(cam.origin[0],cam.origin[1],cam.origin[2]);
    float3 a=mb3d_camera::column(cam,0),b=mb3d_camera::column(cam,1),c=mb3d_camera::column(cam,2);
    float3 local=float3(dot(q,a)/dot(a,a),dot(q,b)/dot(b,b),dot(q,c)/dot(c,c));
    if(!all(isfinite(local))||local.z<=0) return;
    float2 scale=float2(cols[0].angle-cols[1].angle,rows[1].angle-rows[0].angle);
    float2 origin=float2(-cols[0].angle,rows[0].angle);
    float2 pos=float2(i%cam.width,i/cam.width);
    for(uint n=0;n<6;++n) {
        float2 t=origin+scale*pos;
        if(any(abs(t)>=1.5f)) return;
        float2 slope=cam.optic==1?t/cam.primary_planar_z:tan(t)/cos(t.yx);
        float2 residual=pos+local.z*slope-local.xy;
        if(!all(isfinite(residual))) return;
        if(max(abs(residual.x),abs(residual.y))<0.015f) {
            if(any(pos<0)||any(pos>=float2(cam.width,cam.height)-0.5f)) return;
            uint key=(uint(clamp(local.z*16.f,0.f,65534.f))<<16)|i;
            atomic_fetch_min_explicit(winners+pointIndex(uint2(round(pos)),cam.width),key,memory_order_relaxed);
            return;
        }
        float2 deriv=cam.optic==1?float2(1.f/cam.primary_planar_z):1.f/(cos(t)*cos(t)*cos(t.yx));
        pos-=residual/(1.f+local.z*scale*deriv);
    }
}

// One measured sample per 4x4 cell. Prioritize newly visible pixels.
// The blue mask breaks ties and also serves as a separate sampling control.
kernel void select_samples(device const uint* winners [[buffer(0)]],device const uchar* mask [[buffer(1)]],
    device uint* selected [[buffer(2)]],constant uint2& config [[buffer(3)]],uint i [[thread_position_in_grid]]) {
    uint w=config.x, mode=config.y;
    uint2 tile=uint2(i%(w/4),i/(w/4)), base=4*tile;
    uint k=mode==0?0:mask[pointIndex(tile%8u,8)];
    uint2 offset=uint2(k%4,k/4);
    if(mode==2) {
        float best=1e10f;
        for(uint n=0;n<16;n++) {
            uint2 p=uint2(n%4,n/4);
            uint hit=winners[pointIndex(base+p,w)];
            float score=metal::distance(float2(p),float2(k%4,k/4))+(hit==0xffffffffu?0.f:32.f);
            if(score<best) { best=score; offset=p; }
        }
    }
    selected[i]=pointIndex(base+offset,w);
}

// March the center of each beam. Subtract the footprint of its corner rays
// before advancing. These fractal estimators are not certified distance bounds.
// This is an approximate experiment. A DE fault still invalidates the run.
kernel void beams(device float* starts [[buffer(0)]],device uint4* stats [[buffer(1)]],
    constant ExactScene& scene [[buffer(2)]],constant NativeFormulaProgram& program [[buffer(3)]],
    constant uint4& cfg [[buffer(4)]],device const NativeMapDescriptor* maps [[buffer(5)]],
    device const float* pixels [[buffer(6)]],constant uint2& counts [[buffer(7)]],
    constant mb3d_camera::Params& cam [[buffer(8)]],device const mb3d_camera::Axis* cols [[buffer(9)]],
    device const mb3d_camera::Axis* rows [[buffer(10)]],uint i [[thread_position_in_grid]]) {
    uint edge=cfg.x, w=scene.width/edge;
    uint2 base=edge*uint2(i%w,i/w), p=base+edge/2;
    float reach=general_double(scene.max_ray_length);
    auto ray=mb3d_camera::camera_ray(cam,cols[p.x],rows[p.y],p.x,p.y,reach);
    float3 d=vector3(ray.direction), o=vector3(ray.origin);
    float spread=0, radius=0;
    uint fault=ray.fault;
    for(uint j=0;j<4;++j) {
        uint2 q=base+uint2(j%2,j/2)*(edge-1);
        auto r=mb3d_camera::camera_ray(cam,cols[q.x],rows[q.y],q.x,q.y,reach);
        fault|=r.fault;
        radius=max(radius,length(vector3(r.origin)-o)/length(d));
        spread=max(spread,length(vector3(r.direction)-d)/length(d));
    }
    NativeGeometryRecord rec{}; rec.version=kGeneralGeometryVersion;
    NativeResources resources{maps,pixels,counts.x,counts.y,nullptr};
    auto lane=native_initial_state(float3(0),as_type<float>(scene.de_stop),program);
    float z=0.f;
    for(uint step=0;step<min(32u,scene.max_steps)&&!fault;step++) {
        float stop=as_type<float>(scene.de_stop)*(1.f+z*as_type<float>(scene.de_stop_factor));
        auto r=general_de(o+d*z,stop,program,resources,lane,rec);
        if(rec.fault||uint(r.state.iteration)>=general_maximum(r.maximum,uint(program.max_iterations)+(program.de_option==20?1u:0u))) break;
        float margin=1.1f*(radius+z*spread)+2.f*stop;
        float delta=(r.distance-margin)*min(.7f,as_type<float>(scene.z_step_div));
        if(!isfinite(delta)||!isfinite(stop)||stop<=0) { fault=1;break; }
        if(delta<.25f) break;
        z=min(z+delta,reach*.9f);
        if(z>=reach*.9f) break;
    }
    starts[i]=z*(cfg.w?.5f:.85f);
    stats[i]=uint4(fault|rec.fault|rec.formula_fault.code|rec.difs_carried_reads,rec.fp32_range_exits!=0,rec.de_calls,rec.formula_work);
}

kernel void sample_rays(device Point* points [[buffer(0)]],device uint4* stats [[buffer(1)]],
    constant ExactScene& scene [[buffer(2)]],constant NativeFormulaProgram& program [[buffer(3)]],
    constant uint4& cfg [[buffer(4)]],device const NativeMapDescriptor* maps [[buffer(5)]],
    device const float* pixels [[buffer(6)]],constant uint2& counts [[buffer(7)]],
    constant mb3d_camera::Params& cam [[buffer(8)]],device const mb3d_camera::Axis* cols [[buffer(9)]],
    device const mb3d_camera::Axis* rows [[buffer(10)]],constant NativeNormalParams& normals [[buffer(11)]],
    constant mb3d_inside::Params& inside [[buffer(12)]],device const uint* selected [[buffer(13)]],
    device const float* starts [[buffer(14)]],uint i [[thread_position_in_grid]]) {
    uint ordinal=cfg.y+i, pixel=cfg.z?selected[ordinal]:ordinal;
    uint x=pixel%scene.width,y=pixel/scene.width;
    NativeGeometryRecord rec{};rec.version=kGeneralGeometryVersion;
    NativeNormalRecord nr{};nr.version=kGeneralNormalVersion;
    NativeNormalResult normal{};
    mb3d_inside::Record ir{};
    NativeResources resources{maps,pixels,counts.x,counts.y,nullptr};
    auto ray=mb3d_camera::camera_ray(cam,cols[x],rows[y],x,y,general_double(scene.max_ray_length));
    if(cfg.x) ray.cut_depth=starts[(y/cfg.x)*(scene.width/cfg.x)+(x/cfg.x)];
    auto lane=native_initial_state(float3(0),as_type<float>(scene.de_stop),program);
    auto v=general_primary_inside(scene,program,inside,ray,x,y,resources,rec,lane,ir,normals,nr,normal);
    uint fault=rec.fault|rec.formula_fault.code|rec.difs_carried_reads|v.fault|nr.fault|normal.fault|ray.fault|ir.fault;
    float3 hit=vector3(ray.origin)+general_double(v.depth)*vector3(ray.direction);
    if(!all(isfinite(hit)))fault=1;
    float shade=v.rm_result?(.15f+.85f*abs(float(v.normal[2])/32767.f)):-1.f;
    points[ordinal].value=float4(hit,shade);
    stats[ordinal]=uint4(fault,rec.fp32_range_exits!=0,rec.de_calls,rec.formula_work);
}

// Equal reconstruction for regular, blue and prioritized sampling. The nearest
// fresh hit vetoes the cache at large depth departures. A nearby sky ray alone cannot erase a thin hit.
kernel void reconstruct(device const Point* fresh [[buffer(0)]],device const uint* selected [[buffer(1)]],
    device const Point* previous [[buffer(2)]],device const uint* winners [[buffer(3)]],
    device Point* output [[buffer(4)]],constant uint4& cfg [[buffer(5)]],uint i [[thread_position_in_grid]]) {
    int w=cfg.x,h=cfg.y;
    int2 p=int2(i%w,i/w),base=p/4;
    float best=1e9f; uint pick=0;
    for(int y=max(0,base.y-1);y<=min(h/4-1,base.y+1);y++)
    for(int x=max(0,base.x-1);x<=min(w/4-1,base.x+1);x++) {
        uint t=y*(w/4)+x, pixel=selected[t];
        float d=metal::distance(float2(p),float2(pixel%w,pixel/w));
        if(d<best){best=d;pick=t;}
    }
    float4 v=fresh[pick].value;
    if(cfg.z&&best>0&&winners[i]!=0xffffffffu) {
        float4 old=previous[winners[i]&65535u].value;
        if(cfg.z==2||v.w<0||distance(old.xyz,v.xyz)<as_type<float>(cfg.w)*12.f) v=old;
    }
    output[i].value=v;
}
