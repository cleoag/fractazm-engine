// Bounded geometry-only comparison for the two navigation fixtures.
// The only persistent image is a measured depth/normal frame of the same scene.
#include "io/m3p_parser.h"
#include "core/numeric_precision.h"
#include "render/navigation_camera.h"
#include "render/native_metal/render_plan.h"
#include "render/native_metal/wrapper_policy.h"
#include "comparison/metal_exact/scene_host_internal.h"
#include "comparison/metal_exact/metal_device.h"
#include <bit>
#include <cstdio>

namespace {
using namespace mb3d;
using namespace mb3d::native_metal;
namespace gpu=mb3d::metal_exact::gpu;
using gpu::require;
using Buffer=id<MTLBuffer>;
constexpr unsigned side=96, count=side*side;
static_assert(side%8==0 && count<65536);
struct Sample { float x,y,z,shade; };
struct Work { uint32_t fault,range,calls,iterations; };
struct Cost {
    double ms=0,peak=0;
    uint64_t calls=0,iterations=0;
    void add(double milliseconds) {
        ms+=milliseconds;
        peak=std::max(peak,milliseconds);
    }
    void check(Buffer records,unsigned n) {
        auto stats=static_cast<const Work*>(records.contents);
        unsigned range=0;
        for(unsigned i=0;i<n;++i) {
            require(!stats[i].fault,"navigation kernel fault");
            range+=stats[i].range;
            calls+=stats[i].calls;
            iterations+=stats[i].iterations;
        }
        require(range*100<=n,"navigation range limit");
    }
};

// One point per cell, optimized on a periodic 32x32 grid. The objective
// penalizes close pairs, low-frequency power and the two grid harmonics.
constexpr unsigned char mask[64]={
    15,11,3,10,1,1,9,9,
    15,15,7,14,1,1,10,7,
    4,13,7,15,2,2,13,4,
    4,12,1,9,10,1,12,4,
    9,10,1,9,9,10,7,2,
    7,14,1,8,11,11,7,7,
    5,12,5,12,0,5,10,1,
    12,12,4,7,3,3,10,2,
};

void compare(const char* path,const char* library,const char* root,const char* out,bool reverse) {
    auto file=LoadM3PFile(path);
    require(file.success,"M3P load failed");
    auto h=file.header;
    ScopedNumericPrecision precision(PrecisionMode::Native);
    RenderPlanRequest req;
    req.width=req.height=side;
    req.logical_workers=6;
    req.no_ao=req.no_dof=req.no_reflections=req.no_shadows=true;
    req.deterministic=true;
    req.resource_root=root;
    auto prepare=[&](auto header) {
        auto p=PrepareNativeRenderPlan(header,file.addon,req);
        require(p.ready(),p.firstFailure());
        auto &cam=p.scene.camera.device;
        require(cam.width==side&&cam.height==side&&cam.optic<2&&!cam.cut_options&&!cam.stride_extra&&
                !p.primary_random&&p.z_normal_bytes==0&&!p.inside.initial_inside&&!p.inside.volume_light,
                "requires an uncut angular outside view and explicit DE normals");
        return p;
    };
    auto start=prepare(h);
    auto& shader=start.scene.formulas.device;
    std::array<uint32_t,6> ids{};
    for(int i=0;i<6;i++) {
        const auto& slot=shader.slots[i];
        ids[i]=mb3d_native::FormulaPipelineSelector(slot.namespace_id,slot.id,slot.enabled);
    }
    gpu::Metal m(library,start.scene.base.device.formula_kind,0,start.scene.base.device.capability_id,
        false,true,&ids,shader.driver,gpu::DispatchObserver{},1,true,mb3d_native::ProductionWrapperPolicy(shader));
    m.nativeFormulaType=shader.formula_type;
    if(shader.formula_type)m.nativeOrbitDriver2=start.scene.formulas.second.driver;
    m.nativeOutlineDE=1;
    auto trace=m.pipeline(@"sample_rays"),cone=m.pipeline(@"beams"),warp=m.pipeline(@"history");
    auto select=m.pipeline(@"select_samples"),fill=m.pipeline(@"reconstruct");
    printf("SETUP %s GPU=%s compilation_ms=%.2f hits=%llu misses=%llu\n",out,m.device.name.UTF8String,
        m.pipelineCreationMs,(unsigned long long)m.pipelineArchiveHits,(unsigned long long)m.pipelineArchiveMisses);
    const auto budget=NativeDeviceBudget(m.device.recommendedMaxWorkingSetSize);
    const auto begin=gpu::Clock::now();
    uint64_t bytes=0;
    auto buffer=[&](size_t n,const void* source=nullptr) {
        bytes+=std::max<size_t>(4,n);
        require(bytes<=budget&&n<=m.device.maxBufferLength,"buffer budget");
        auto b=m.buffer(std::max<size_t>(4,n)); if(source&&n)memcpy(b.contents,source,n);
        return b;
    };
    auto points=[&]{return buffer(count*sizeof(Sample));};
    Buffer prior=points(),ref=points(),result=points(),draft=points();
    Buffer stats=buffer(count*sizeof(Work)),starts=buffer(count*sizeof(float));
    Buffer winners=buffer(count*4),selected=buffer(count/16*4),blue=buffer(sizeof mask,mask);
    auto runView=[&](PreparedRenderPlan& p,const char* pose,bool initial) {
        auto& s=p.scene;
        const auto layout=PlanNativeRenderResources(p,{uint64_t(m.device.maxBufferLength),uint64_t(m.device.recommendedMaxWorkingSetSize)});
        require(!layout.primary_persistent&&layout.primary_state.independent&&!layout.primary_state.conditional,
                "requires unconditional primary independence");
        auto& f=s.formulas;
        std::vector<mb3d_native::NativeFormulaProgram> program{f.device};
        if(f.program_count()==2)program.push_back(f.second);
        Buffer scene=buffer(sizeof(s.base.device),&s.base.device);
        Buffer programs=buffer(program.size()*sizeof(program[0]),program.data());
        Buffer maps=buffer(f.maps.size()*sizeof(f.maps[0]),f.maps.data());
        Buffer pixels=buffer(f.map_pixels.size()*sizeof(float),f.map_pixels.data());
        Buffer cols=buffer(side*sizeof(s.camera.columns[0]),s.camera.columns.data());
        Buffer rows=buffer(side*sizeof(s.camera.rows[0]),s.camera.rows.data());
        const unsigned sizes[]={unsigned(f.maps.size()),unsigned(f.map_pixels.size())};
        const auto& cam=s.camera.device;
        auto dispatch=[&](Cost& cost,id<MTLComputePipelineState> kernel,unsigned n,auto bind) {
            require(gpu::elapsed(begin)<180000,"navigation diagnostic deadline");
            cost.add(gpu::dispatchStage(m,kernel,n,bind));
        };
        auto pass=[&](Cost& cost,Buffer dst,unsigned edge,bool sparse,bool coarse,bool guarded=false) {
            unsigned n=coarse?count/(edge*edge):sparse?count/16:count;
            for(unsigned base=0;base<n;base+=2048) {
                unsigned cfg[]={edge,base,unsigned(sparse),unsigned(guarded)};
                dispatch(cost,coarse?cone:trace,std::min(2048u,n-base),[&](id<MTLComputeCommandEncoder> e) {
                    [e setBuffer:dst offset:0 atIndex:0]; [e setBuffer:stats offset:0 atIndex:1];
                    [e setBuffer:scene offset:0 atIndex:2]; [e setBuffer:programs offset:0 atIndex:3];
                    [e setBytes:cfg length:sizeof(cfg) atIndex:4]; [e setBuffer:maps offset:0 atIndex:5];
                    [e setBuffer:pixels offset:0 atIndex:6]; [e setBytes:sizes length:sizeof(sizes) atIndex:7];
                    [e setBytes:&cam length:sizeof(cam) atIndex:8];
                    [e setBuffer:cols offset:0 atIndex:9]; [e setBuffer:rows offset:0 atIndex:10];
                    if(!coarse) {
                        [e setBytes:&p.normals length:sizeof(p.normals) atIndex:11];
                        [e setBytes:&p.inside length:sizeof(p.inside) atIndex:12];
                        [e setBuffer:selected offset:0 atIndex:13]; [e setBuffer:starts offset:0 atIndex:14];
                    }
                });
            }
            cost.check(stats,n);
        };
        auto score=[&](const char* name,Buffer image,Cost cost,double wall,bool cached,bool sparse) {
            // Diagnostics after the fence. No host pixels feed any kernel.
            const auto* target=static_cast<const Sample*>(ref.contents);
            const auto* data=static_cast<const Sample*>(image.contents);
            if(sparse) {
                auto indices=static_cast<const unsigned*>(selected.contents);
                for(unsigned k=0;k<count/16;++k) {
                    unsigned j=indices[k];
                    require(j<count&&j%side/4+(j/side/4)*(side/4)==k,"wrong sample cell");
                    require(!memcmp(data+j,target+j,sizeof(Sample)),"measured pixel differs from dense");
                }
            }
            unsigned missing=0,ghost=0,hit=0,reused=0,landed=0;
            double error=0;
            auto keys=static_cast<const unsigned*>(winners.contents);
            auto old=static_cast<const Sample*>(prior.contents);
            for(unsigned j=0;j<count;j++) {
                const auto a=target[j].shade,b=data[j].shade;
                hit+=a>=0;missing+=a>=0&&b<0;ghost+=a<0&&b>=0;
                error+=std::abs(std::max(a,0.f)-std::max(b,0.f));
                if(cached&&keys[j]!=~0u) {
                    ++landed;
                    if(!memcmp(&data[j],&old[keys[j]&65535],sizeof(Sample)))++reused;
                }
            }
            printf("CASE %s %s %s gpu=%.3f peak=%.3f wall=%.3f calls=%llu work=%llu mae=%.3f hit=%u missing=%u ghost=%u reused=%u landed=%u\n",
                out,pose,name,cost.ms,cost.peak,wall,(unsigned long long)cost.calls,(unsigned long long)cost.iterations,
                error*255/count,hit,missing,ghost,reused,landed);
#if !TARGET_OS_IPHONE
            std::ofstream raw(std::string(out)+"-"+pose+"-"+name+".bin",std::ios::binary);
            raw.write(reinterpret_cast<const char*>(data),sizeof(Sample)*count);
#endif
        };
        Cost prep;
        if(initial) { pass(prep,prior,0,false,false);return; }
        pass(prep,ref,0,false,false);
        auto evaluate=[&](int mode) {
            @autoreleasepool {
                Cost cost;
                auto began=gpu::Clock::now();
                const bool cached=mode==3||mode==4||mode==8;
                if(mode==0||(mode>=5&&mode<=7)) {
                    unsigned edge=mode==0?0:mode==6?8:4;
                    if(edge)pass(cost,starts,edge,false,true,mode==7);
                    pass(cost,result,edge,false,false);
                } else {
                    if(cached) {
                        memset(winners.contents,255,winners.length);
                        dispatch(cost,warp,count,[&](id<MTLComputeCommandEncoder> e) {
                            [e setBuffer:prior offset:0 atIndex:0];[e setBuffer:winners offset:0 atIndex:1];
                            [e setBytes:&cam length:sizeof(cam) atIndex:2];
                            [e setBuffer:cols offset:0 atIndex:3];[e setBuffer:rows offset:0 atIndex:4];
                        });
                    }
                    const unsigned config[]={side,mode==1?0u:(mode==4||mode==8)?2u:1u};
                    dispatch(cost,select,count/16,[&](id<MTLComputeCommandEncoder> e) {
                        [e setBuffer:winners offset:0 atIndex:0];[e setBuffer:blue offset:0 atIndex:1];
                        [e setBuffer:selected offset:0 atIndex:2];[e setBytes:config length:sizeof(config) atIndex:3];
                    });
                    pass(cost,draft,0,true,false);
                    const unsigned display[]={side,side,mode==8?2u:unsigned(cached),std::bit_cast<unsigned>(std::hypot(cam.matrix[0][0],cam.matrix[0][1],cam.matrix[0][2]))};
                    dispatch(cost,fill,count,[&](id<MTLComputeCommandEncoder> e) {
                        [e setBuffer:draft offset:0 atIndex:0];[e setBuffer:selected offset:0 atIndex:1];
                        [e setBuffer:prior offset:0 atIndex:2];[e setBuffer:winners offset:0 atIndex:3];
                        [e setBuffer:result offset:0 atIndex:4];[e setBytes:display length:sizeof(display) atIndex:5];
                    });
                }
                const char* names[]={"dense","grid","blue","cache","priority","cone4","cone8","half4","retain"};
                if(mode==0)require(!memcmp(ref.contents,result.contents,sizeof(Sample)*count),"dense mismatch");
                score(names[mode],result,cost,gpu::elapsed(began),cached,mode==1||mode==2||cached);
            }
        };
        for(int i=0;i<=8;++i)evaluate(reverse?8-i:i);
    };
    runView(start,"start",true);
    h.dZoom*=1.04;
    auto zoom=prepare(h);runView(zoom,"zoom",false);
    auto rotated=file.header;
    navigation::Camera camera(rotated);camera.rotate(.075,.025,false);camera.write(rotated);
    auto turn=prepare(rotated);runView(turn,"turn",false);
    auto wide=file.header;
    wide.dZoom*=1.6;
    auto large=prepare(wide);runView(large,"large",false);
}
}

#if !TARGET_OS_IPHONE
int main(int argc,char** argv) {
    @autoreleasepool {
        if(argc!=6) { fprintf(stderr,"usage: probe scene library root label reverse\n"); return 2; }
        try { compare(argv[1],argv[2],argv[3],argv[4],std::atoi(argv[5])); }
        catch(const std::exception& e){fprintf(stderr,"FAILED %s\n",e.what());return 1;}
    }
    return 0;
}
#endif
