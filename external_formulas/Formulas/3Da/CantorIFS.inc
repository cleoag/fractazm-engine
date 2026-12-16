// CantorIFS.inc — Canonical double-precision formula
// This is the SOURCE OF TRUTH. Metal float version is auto-generated from this file.

// Metal Template for Formula: CantorIFS
// Hand-ported from ASM: 235 bytes, DEoption=2
// 3D Cantor dust IFS with dual rotation matrices

constexpr unsigned int FORMULA_CANTORIFS = 10171;
#if defined(_MSC_VER) && defined(_M_X64)
extern "C" void CantorIFSOriginal_x87(double* state, const double* params);
#endif

// x87 0019..0052 leaves R1 * abs(p) in row order before the fold.
// The second multiply crosses X and Y on both sides (007C..00B3).
// Keep the Win64 instruction path and the portable CPU/Metal path aligned.

template<>
cpu_double3 execute_formula<FORMULA_CANTORIFS>(cpu_double3 p, constant double* params, double &de) {
#if defined(_MSC_VER) && defined(_M_X64)
    double state[] = {p.x,p.y,p.z,de};
    CantorIFSOriginal_x87(state,params);
    de=state[3];
    return cpu_double3(state[0],state[1],state[2]);
#else
    const double Scale   = params[0];   // [PVar-0x10] default: 3
    const double CScaleX = params[1];   // [PVar-0x18] default: 1
    const double CScaleY = params[2];   // [PVar-0x20] default: 1
    const double CScaleZ = params[3];   // [PVar-0x28] default: 1

    // Rotation1 from 3 Euler angles (degrees)
    RotMatrix3 R1 = rotMatrix3FromFloats(params, 4);

    // Rotation2 from 3 Euler angles (degrees)
    RotMatrix3 R2 = rotMatrix3FromFloats(params, 13);

    // Step 1: Absolute values (Cantor dust uses absolute coordinates)
    double x = abs(p.x);
    double y = abs(p.y);
    double z = abs(p.z);

    cpu_double3 a_vec = R1 * cpu_double3(x, y, z);
    double A = a_vec.x;
    double B = a_vec.y;
    double C = a_vec.z;

    // Step 3: Sierpinski tetrahedron fold (identical to Sierpinski3)
    // 0x52: fchs -> -A; compare with B; conditional swap
    double s0 = -A;
    if (s0 >= B) { double t = s0; s0 = B; B = t; }
    if (s0 >= C) { double t = s0; s0 = C; C = t; }
    s0 = -s0;

    double s1 = -B;
    if (s1 >= C) { double t = s1; s1 = C; C = t; }
    s1 = -s1;

    // 007C loads ST(1) first. After the dot products the stack
    // holds row 1, row 0, row 2. Offsets still use their original axes.
    cpu_double3 b_vec = R2 * cpu_double3(s1, s0, C);
    de = de * Scale;
    double k = Scale - 1.0;
    double out_x = b_vec.y * Scale - k * CScaleX;
    double out_y = b_vec.x * Scale - k * CScaleY;
    double out_z = b_vec.z * Scale - k * CScaleZ;
    return cpu_double3(out_x, out_y, out_z);
#endif
}

// Formula metadata
constant FormulaInfo formula_info_CantorIFS = {
    .id = FORMULA_CANTORIFS,
    .name = "CantorIFS",
    .param_count = 10,
    .complexity = 710,
    .uses_transcendental = true
};

/*
Original M3 Description:
Modified from OctahedronIFS, another 'classic', the 3D Cantor dust.

Mathematical Formula:
  1. Take absolute values: x=|x|, y=|y|, z=|z|
  2. Apply Rotation1 matrix
  3. Sierpinski tetrahedron fold (negate-compare-swap pattern)
  4. Apply Rotation2 matrix
  5. Scale all by Scale, DE *= Scale
  6. Offset: subtract (Scale-1) * CScale from each axis

Parameters:
  [0]  Scale: double (default: 3)
  [1]  CScale_X: double (default: 1)
  [2]  CScale_Y: double (default: 1)
  [3]  CScale_Z: double (default: 1)
  [4-6]  Rotation1 angles (degrees, from .3SingleAngles)
  [7-9]  Rotation2 angles (degrees, from .3SingleAngles)

PVar layout:
  [PVar-0x10] = Scale
  [PVar-0x18] = CScale_X
  [PVar-0x20] = CScale_Y
  [PVar-0x28] = CScale_Z
  [PVar-0x2C..-0x4C] = Rotation1 matrix (9 singles)
  [PVar-0x50..-0x70] = Rotation2 matrix (9 singles)
*/
