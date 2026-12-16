// Generated from 3D/MagVsXYZabs.inc; ARM branch, Native FP32.
// Qualification: NOT RUN. Do not count source emission as GPU support.
#include "../stable_math.metal.h"
#pragma once
namespace mb3d_native { namespace formula_3601 {
template<uint ID> FormulaVec3 execute_formula(FormulaVec3, FormulaParams, thread float&);
template<uint ID> FormulaVec3 execute_formula_with_direct_map(FormulaVec3, FormulaParams, thread float&, bool);
template<uint ID> FormulaVec3 execute_formula_with_sphere_map(FormulaVec3, FormulaParams, thread float&, bool);
template<uint ID> FormulaVec3 execute_formula_dIFS(FormulaVec3 p, FormulaParams a, thread float& v, thread float& d) { a[60]=v; auto r=execute_formula<ID>(p,a,d); v=a[60]; return r; }
template<uint ID> FormulaVec3 execute_formula_dIFS_transform(FormulaVec3 p, FormulaParams a, thread float& v) { a[60]=v; float d=v; auto r=execute_formula<ID>(p,a,d); v=a[60]; return r; }
constant constexpr unsigned int FORMULA_MAGVSXYZABS = 3601;
 template < > FormulaVec3 execute_formula < FORMULA_MAGVSXYZABS > ( FormulaVec3 p , FormulaParams params , thread float & de ) {
 if ( params . resources -> orbit_error && mag_residual_domain ( p , * params . resources -> orbit_error ) ) return mag_point ( p , params , * params . resources -> orbit_error );
 const float Power = params [ 0 ];
 const float Axiom_1 = params [ 1 ];
 const float Axiom_2 = params [ 2 ];
 const float CxM = params [ 3 ];
 const float CyM = params [ 4 ];
 const float CzM = params [ 5 ];
 const float Cx = params [ 8 ];
 const float Cy = params [ 9 ];
 const float Cz = params [ 10 ];
 float x = p . x , y = p . y , z = p . z;
 const float qnan = NAN;
 float a = Axiom_2;
 float b = Power * Axiom_1;
 float r_sq = x * x + y * y + z * z;
 if ( r_sq == 0.0f || ! metal :: isfinite ( r_sq ) ) {
 return FormulaVec3 ( qnan , qnan , qnan );

}
 float r = sqrt ( r_sq );
 if ( ! metal :: isfinite ( r ) ) {
 return FormulaVec3 ( qnan , qnan , qnan );

}
 float n_x = sqrt ( a * x * x + r_sq );
 float n_y = sqrt ( a * y * y + r_sq );
 float n_z = sqrt ( a * z * z + r_sq );
 n_x = mb3d_fp32 :: magnitude_power ( n_x , Power );
 n_y = mb3d_fp32 :: magnitude_power ( n_y , Power );
 n_z = mb3d_fp32 :: magnitude_power ( n_z , Power );
 if ( ! metal :: isfinite ( n_x ) || ! metal :: isfinite ( n_y ) || ! metal :: isfinite ( n_z ) ) {
 return FormulaVec3 ( qnan , qnan , qnan );

}
 float theta = mb3d_fp32 :: scaled_angle_cosine ( r , b * fabs ( x ) , Axiom_1 , CxM );
 float phi = mb3d_fp32 :: scaled_angle_cosine ( r , b * fabs ( y ) , Axiom_1 , CxM );
 float tango = mb3d_fp32 :: scaled_angle_cosine ( r , b * fabs ( z ) , Axiom_1 , CxM );
 if ( ! metal :: isfinite ( theta ) || ! metal :: isfinite ( phi ) || ! metal :: isfinite ( tango ) ) {
 return FormulaVec3 ( qnan , qnan , qnan );

}
 float out_x = fabs ( n_x * theta + Cx * CxM );
 float out_y = fabs ( n_y * phi + Cy * CyM );
 float out_z = fabs ( n_z * tango + Cz * CzM );
 if ( ! metal :: isfinite ( out_x ) || ! metal :: isfinite ( out_y ) || ! metal :: isfinite ( out_z ) ) {
 return FormulaVec3 ( qnan , qnan , qnan );

}
 return FormulaVec3 ( out_x , out_y , out_z );

}

}}
