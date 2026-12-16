#pragma once
#include <metal_stdlib>
// Metal transcendental functions differ by a few ULPs between GPU families.
// Keep sensitive DE and MagVsXYZabs operations on the same FP32 path.
namespace mb3d_fp32 {
using namespace metal;

// ln(m) = 2 atanh(t), m in [1/sqrt(2), sqrt(2)], |t| <= 0.172.
// Retain the platform result for nonpositive and exceptional arguments.
inline float ln(float x) {
    if (!isfinite(x) || x<=0.f) return log(x);
    int e;
    float m=frexp(x,e);
    if (m<0.7071067811865475f){m+=m;--e;}
    const float t=(m-1.f)/(m+1.f),q=t*t;
    float a=fma(q,1.f/11.f,1.f/9.f);
    a=fma(q,a,1.f/7.f);
    a=fma(q,a,1.f/5.f);
    a=fma(q,a,1.f/3.f);
    return fma(float(e),0.6931471805599453f,fma(2.f*t*q,a,2.f*t));
}

inline float reduced_sine(float t) {
    const float q=-t*t;
    float a=fma(q,1.f/6227020800.f,1.f/39916800.f);
    a=fma(q,a,1.f/362880.f);
    a=fma(q,a,1.f/5040.f);
    a=fma(q,a,1.f/120.f);
    a=fma(q,a,1.f/6.f);
    return fma(t*q,a,t);
}

// sin(pi/2 - |x|) on one half-period. Split pi/2 near the zero of cos.
inline float cosine(float x) {
    x=abs(x);
    if (!(x<=3.1415926536f)) return cos(x);
    const float t=(1.5707963267948966f-x)-4.37113882867e-8f;
    return reduced_sine(t);
}

struct Angle {float base,low,offset;};
inline Angle first_quadrant(float y,float x) {
    float t=min(x,y)/max(x,y);
    const bool reduce=t>0.41421356f;
    // Subtract before dividing near the diagonal. Avoid overflow in the sum.
    if (reduce) t=max(x,y)>0x1.fffffep126f ? (t-1.f)/(t+1.f)
                                          : (min(x,y)-max(x,y))/(min(x,y)+max(x,y));
    // Correct the quotient with its FMA remainder.
    if(reduce&&max(x,y)<=0x1.fffffep126f){
        const float h=max(x,y),l=min(x,y),s=h+l;
        t+=fma(-t,l-(s-h),fma(-t,s,l-h))/s;
    }else if(!reduce)t+=fma(-t,max(x,y),min(x,y))/max(x,y);
    const float q=-t*t;
    float a=fma(q,1.f/19.f,1.f/17.f);
    a=fma(q,a,1.f/15.f);
    a=fma(q,a,1.f/13.f);
    a=fma(q,a,1.f/11.f);
    a=fma(q,a,1.f/9.f);
    a=fma(q,a,1.f/7.f);
    a=fma(q,a,1.f/5.f);
    a=fma(q,a,1.f/3.f);
    const float v=fma(t*q,a,t);
    const float base=reduce?0.7853981634f:y>x?1.5707963268f:0.f;
    const float low=reduce?-2.18556941433e-8f:y>x?-4.37113882867e-8f:0.f;
    return {base,low,y>x?-v:v};
}

// Fold atan2 into [-pi/8, pi/8]. Keep the multiple of pi/4 separate until
// computing the cosine so a small result survives cancellation near pi/2.
inline float scaled_angle_cosine(float y,float x,float scale,float bias) {
    if (!(x>=0.f && y>0.f && isfinite(x) && isfinite(y))) return cosine(scale*atan2(y,x)+bias);
    const auto a=first_quadrant(y,x);
    const float base=a.base,low=a.low;
    const float angle=base+(low+a.offset);
    const float z=fma(scale,angle,bias);
    if(!(z>=0.f && z<=3.1415926536f) || abs(scale)>4.f)return cosine(z);
    const float remainder=fma(-scale,a.offset,fma(-scale,base,1.5707963268f)-bias)
                          +(-4.37113882867e-8f-scale*low);
    return reduced_sine(remainder);
}


inline float magnitude_power(float x,float y) {
    if (y==1.25f && x>=0.f) return x*sqrt(sqrt(x));
    if (y==2.f) return x*x;
    return pow(x,y);
}

// Reduce to the nearest quadrant with a split pi/2. Keep the platform
// reduction for large arguments where the quotient may lose low bits.
inline float2 circular(float x) {
    if(!(abs(x)<=8192.f))return float2(sin(x),cos(x));
    const float n=rint(x*.63661977236758f);
    const float t=fma(n,4.37113882867e-8f,fma(-n,1.5707963267948966f,x));
    const float q=-t*t;
    float c=fma(q,1.f/479001600.f,1.f/3628800.f);
    c=fma(q,c,1.f/40320.f);
    c=fma(q,c,1.f/720.f);
    c=fma(q,c,1.f/24.f);
    c=fma(q,c,.5f);
    c=fma(q,c,1.f);
    const float s=reduced_sine(t);
    const float2 pair=(int(n)&1)?float2(c,-s):float2(s,c);
    return (int(n)&2)?-pair:pair;
}
inline float polar(float yy,float xx) {
    const float x=abs(xx),y=abs(yy);
    if(!(isfinite(x)&&isfinite(y))||max(x,y)==0.f)return atan2(yy,xx);
    const auto a=first_quadrant(y,x);
    const float angle=a.base+(a.low+a.offset);
    return copysign(xx<0.f?3.14159265359f-angle:angle,yy);
}
}
