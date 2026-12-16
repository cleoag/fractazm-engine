// Display only. The renderer never receives the cache's colour or depth.
let cacheSource = """
#include <metal_stdlib>
using namespace metal;
struct Params {
    float4 right, down, forward; // source basis in target axes and eye delta, in target pixels
    float4 depth; // source step / target step, angular step, inverse Z multiplier, depth factor
    float4 view; // source and target planar Z, target angular step, current view
    float4 size; // full source and destination grids
    float4 grid; // sample width, stride, horizontal and vertical offsets
};

kernel void projectHits(device const ushort *depth, device atomic_uint *winners,
                        constant Params &p, constant uint &base, constant uchar *cells, uint i [[thread_position_in_grid]]) {
    uint w=uint(p.grid.x);
    float2 pixel=float2(i%w,i/w)*p.grid.y+p.grid.zw;
    if(p.grid.z<0.f){
        uint k=cells[i];
        pixel=float2(i%w,i/w)*4.f+float2(k%4,k/4);
    }
    float2 dest=pixel*p.size.zw/p.size.xy;
    uint key=base+i; // 18-bit sample index. Current measurements win unconditionally.
    if (p.view.w==0 && depth[base+i]<=32767) {
        float2 start=pixel-p.size.xy*.5f, a=start*p.depth.y;
        float3 ray=p.view.x>0 ? float3(a,p.view.x) : float3(sin(a),cos(a.x)*cos(a.y));
        float z=(8388224.f-256.f*float(depth[base+i]))*p.depth.z;
        float3 local=float3(start*p.depth.x,0.f)+normalize(ray)*(z*(z+2.f)*p.depth.w);
        float4 v=float4(local,1.f);
        float3 q=float3(dot(p.right,v),dot(p.down,v),dot(p.forward,v));
        if (!all(isfinite(q)) || q.z<=0) return;
        float2 uv=q.xy/(1.f+q.z*p.view.z/(p.view.y>0?p.view.y:1.f));
        if (p.view.y==0) {
            // At wide FOV a linear estimate can start beyond the tangent
            // singularity. Solve both axes together, including the cross terms.
            uv=atan(uv*p.view.z)/p.view.z;
            for (int j=0;j<8;j++) {
                float2 t=clamp(uv*p.view.z,-1.5f,1.5f);
                uv=t/p.view.z;
                float2 c=cos(t), a=tan(t);
                float2 residual=uv+q.z*a/c.yx-q.xy;
                if (max(abs(residual.x),abs(residual.y))<.01f) break;
                if (j==7) return;
                float2 diagonal=1.f+q.z*p.view.z/(c*c*c.yx);
                float2 off=q.z*p.view.z*a.x*a.y/c.yx;
                float det=diagonal.x*diagonal.y-off.x*off.y;
                uv-=(diagonal.yx*residual-off*residual.yx)/det;
            }
        }
        dest=uv+p.size.zw*.5f;
        key|=max(1u,as_type<uint>(q.z)>>18)<<18;
    } else if (p.view.w==0) {
        key|=0xfffc0000u; // MB3D background stays in screen coordinates
    }
    dest=round(dest);
    if (!all(isfinite(dest)) || any(dest<0) || any(dest>=p.size.zw)) return;
    uint slot=uint(dest.y)*uint(p.size.z)+uint(dest.x);
    atomic_fetch_min_explicit(winners+slot,key,memory_order_relaxed);
}

kernel void displayHits(device const uint *winners, device const uint *colors, device uint *out,
                        device atomic_uint *counts, constant uint2 &size, uint i [[thread_position_in_grid]]) {
    uint key=winners[i];
    int2 pos=int2(i%size.x,i/size.x);
    if (key!=0xffffffffu) {
        atomic_fetch_add_explicit(counts+(pos.y%4)*4+pos.x%4,1u,memory_order_relaxed);
        if (key>>18) atomic_fetch_add_explicit(counts+16,1u,memory_order_relaxed);
    } else {
        // Fill only for display. Prefer background across a depth edge.
        for(int r=1;r<=5 && key==0xffffffffu;r++) {
            for(int y=-r;y<=r;y++) for(int x=-r;x<=r;x++) {
                int2 q=pos+int2(x,y);
                if (max(abs(x),abs(y))!=r || any(q<0) || any(q>=int2(size))) continue;
                uint k=winners[q.y*size.x+q.x];
                if(k!=0xffffffffu && (key==0xffffffffu || k>key)) key=k;
            }
        }
        if(key==0xffffffffu) atomic_fetch_add_explicit(counts+17,1u,memory_order_relaxed);
    }
    out[i]=key==0xffffffffu?0u:colors[key&0x3ffffu];
}

// Keep all directly measured hits on the finer grid. Count only those
// at the rounded positions of actual sites on the lower resolution grid.
// Interpolation below is display-only, never an input to projection.
kernel void resolveHistory(device const uint *winners, device const uchar4 *colors,
                           device uchar4 *out, device atomic_uint *counts,
                           constant uint4 &size, uint i [[thread_position_in_grid]]) {
    int2 pos=int2(i%size.x,i/size.x);
    uint key=winners[i];
    if (key!=0xffffffffu) {
        float2 site=round(float2(pos)*float2(size.zw)/float2(size.xy));
        if (all(site<float2(size.zw)) &&
            all(round(site*float2(size.xy)/float2(size.zw))==float2(pos))) {
            uint offset=4*(uint(site.y)%4)+uint(site.x)%4;
            atomic_fetch_add_explicit(counts+offset,1u,memory_order_relaxed);
        }
        if (key>>18) atomic_fetch_add_explicit(counts+16,1u,memory_order_relaxed);
        out[i]=colors[key&0x3ffffu];
        return;
    }

    // Visit each square perimeter once. Stop after the first occupied
    // ring and its immediate neighbours. The 192:64 grid needs up to
    // 12 pixels at the border, even when every fresh ray arrived.
    float3 rgb=0;
    float sum=0;
    for (int r=1;r<=14;r++) {
        bool last=sum>0;
        int2 d=int2(-r,-r);
        for(int side=0;side<4;side++) {
            int2 step=side==0?int2(1,0):side==1?int2(0,1):side==2?int2(-1,0):int2(0,-1);
            for(int j=0;j<2*r;j++,d+=step) {
                int2 q=pos+d;
                if(any(q<0)||any(q>=int2(size.xy))) continue;
                uint k=winners[q.y*size.x+q.x];
                if(k==0xffffffffu) continue;
                float weight=1.f/dot(float2(d),float2(d));
                rgb+=weight*float3(colors[k&0x3ffffu].xyz);
                sum+=weight;
            }
        }
        if(last) break;
    }
    if(sum>0) out[i]=uchar4(uchar3(round(rgb/sum)),255);
    else {
        atomic_fetch_add_explicit(counts+17,1u,memory_order_relaxed);
        out[i]=uchar4(0);
    }
}

// Pick one new ray per 4x4 cell. Only direct winners can cover a site.
// Search in history pixels so even a hit between sampling sites counts.
kernel void selectCells(device const uint *winners, device uchar *offsets,
                        constant uint4 &size, constant uint &phase,
                        uint i [[thread_position_in_grid]]) {
    uint cols=(size.z+3)/4;
    uint2 origin=uint2(i%cols,i/cols)*4;
    float2 scale=float2(size.xy)/float2(size.zw);
    int radius=min(6,int(ceil(2.f*max(scale.x,scale.y))));
    float best=-1.f;
    uint chosen=0;
    for(uint k=0;k<16;k++){
        uint2 site=origin+uint2(k%4,k/4);
        if(any(site>=size.zw))continue;
        int2 center=int2(round(float2(site)*float2(size.xy)/float2(size.zw)));
        float nearest=5.f;
        uint lo=0x3fffu,hi=0;
        for(int y=-radius;y<=radius;y++)for(int x=-radius;x<=radius;x++){
            int2 q=center+int2(x,y);
            if(any(q<0)||any(q>=int2(size.xy)))continue;
            uint key=winners[q.y*size.x+q.x];
            if(key==0xffffffffu)continue;
            float2 d=float2(x,y)/scale;
            nearest=min(nearest,dot(d,d));
            uint z=key>>18;
            if(z){lo=min(lo,z);hi=max(hi,z);}
        }
        // Depth buckets include the background. Prefer holes along a
        // silhouette over equally empty space. Rotate ties across frames.
        uint hash=(i*1664525u+phase*1013904223u+k*2246822519u);
        hash=(hash^(hash>>16))*0x7feb352du;
        float tie=float(hash>>24)/256.f;
        float score=nearest+(nearest>0.f && hi>lo+1u ? 1.f:0.f)+tie*.25f;
        if(score>best){best=score;chosen=k;}
    }
    offsets[i]=uchar(chosen);
}
"""
