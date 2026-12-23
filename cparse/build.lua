-- Build the parser: luajit build.lua [output file, default ../src/ffi/cparse_bc.h]
--
-- cparse.lua names the constants of src/ffi/ctype.h. They are replaced by numbers here,
-- so that using one costs no table or upvalue access. The text keeps its line
-- numbers.
--
-- Writes the stripped bytecode as a C header. Any LuaJIT 2.1 gives the same.
local tobit, lshift = bit.tobit, bit.lshift

local value = {}
local function enum(prefix, list, f)
  local n = 0
  for name in list:gmatch("%S+") do
    value[prefix .. name] = f(n)
    n = n + 1
  end
end
local function number(n) return n end

local TYPES = "NUM STRUCT PTR ARRAY VOID ENUM FUNC TYPEDEF ATTRIB FIELD BITFIELD CONSTVAL EXTERN KW"
enum("CT_", TYPES, number)
enum("CTINFO_", TYPES, function(n) return lshift(n, 28) end)
enum("CTINFO_", "NONE QUAL ALIGN SUBTYPE REDIR BAD", function(n) return lshift(8, 28) + n * 65536 end)
enum("CTID_", [[NONE VOID CVOID BOOL CCHAR INT8 UINT8 INT16 UINT16 INT32 UINT32 INT64 UINT64
  INT128 UINT128 FLOAT DOUBLE COMPLEX_FLOAT COMPLEX_DOUBLE P_VOID P_CVOID P_CCHAR P_UINT8
  A_CCHAR CTYPEID]], number)
enum("CDF_", [[VOID BOOL CHAR INT FP LONG LONGLONG SHORT COMPLEX SIGNED UNSIGNED CONST VOLATILE
  RESTRICT INLINE TYPEDEF EXTERN STATIC AUTO REGISTER]], function(n) return 2 ^ n end)
for name, v in pairs{
  CTF_BOOL = 0x08000000, CTF_FP = 0x04000000, CTF_CONST = 0x02000000,
  CTF_VOLATILE = 0x01000000, CTF_UNSIGNED = 0x00800000, CTF_LONG = 0x00400000,
  CTF_VLA = 0x00100000, CTF_REF = 0x00800000, CTF_VECTOR = 0x08000000,
  CTF_COMPLEX = 0x04000000, CTF_UNION = 0x00800000, CTF_VARARG = 0x00800000,
  CTF_QUAL = 0x03000000, CTF_ALIGN = 0x000f0000, CTALIGN_1 = 0x00010000,
  CTFP_ALIGNED = 1, CTFP_PACKED = 2,
  CTMASK_NUM = tobit(0xf0000000), CTMASK_XATTRIB = tobit(0xf0ff0000),
  CDF_SCL = 0x000f8000,
  MODE_ABSTRACT = 2, MODE_DIRECT = 4, MODE_FIELD = 8, MODE_CDEF = 4, MODE_TYPE = 18,
} do value[name] = v end

local dir = arg[0]:match("^(.*)/[^/]*$") or "."
local embed = dofile(dir .. "/../tools/embed.lua")

local text = embed.read(dir .. "/cparse.lua"):gsub("%f[%w_][CM]%u+_[%u%d][%u%d_]*%f[^%w_]", function(name)
  return tostring(value[name] or error("unknown name " .. name))
end)
text = text:gsub("bnot(%([%d+ -]+%))", function(e)  -- LuaJIT does not fold bnot().
  return "(" .. bit.bnot(loadstring("return " .. e)()) .. ")"
end)
embed.write(arg[1] or dir .. "/../src/ffi/cparse_bc.h", "lj_cparse_bc", "cparse", text)
