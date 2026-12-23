-- Build the compiler: luajit build.lua [output file, default ../src/compile/compile_bc.h]
--
-- compiler.lua names opcodes BC_* and expression kinds V_*. They are replaced
-- by numbers here, so that using one costs no table or upvalue access. The text
-- keeps its line numbers.
--
-- Writes the stripped bytecode as a C header. Any LuaJIT 2.1 gives the same.

local OPCODES = [[
ISLT ISGE ISLE ISGT ISEQV ISNEV ISEQS ISNES ISEQN ISNEN ISEQP ISNEP
ISTC ISFC IST ISF ISTYPE ISNUM MOV NOT UNM LEN
ADDVN SUBVN MULVN DIVVN MODVN ADDNV SUBNV MULNV DIVNV MODNV
ADDVV SUBVV MULVV DIVVV MODVV POW CAT
KSTR KCDATA KSHORT KNUM KPRI KNIL
UGET USETV USETS USETN USETP UCLO FNEW
TNEW TDUP GGET GSET TGETV TGETS TGETB TGETR TSETV TSETS TSETB TSETM TSETR
CALLM CALL CALLMT CALLT ITERC ITERN VARG ISNEXT RETM RET RET0 RET1
FORI JFORI FORL IFORL JFORL ITERL IITERL JITERL LOOP ILOOP JLOOP JMP
BNOT BAND BOR BXOR BSHL BSHR BSAR
FUNCF IFUNCF JFUNCF FUNCV IFUNCV JFUNCV FUNCC FUNCCW]]

-- Order matters: constants first, K* up to KNUM, then variables, then results.
local KINDS = [[KNIL KFALSE KTRUE KSTR KNUM KCDATA LOCAL UPVAL GLOBAL INDEXED JMP RELOC NONRELOC CALL CALLNAV VOID]]

local dir = arg[0]:match("^(.*)/[^/]*$") or "."
local embed = dofile(dir .. "/../tools/embed.lua")

local value = {}
for prefix, list in pairs{ BC_ = OPCODES, V_ = KINDS } do
  local n = 0
  for name in list:gmatch("%S+") do
    value[prefix .. name] = n
    n = n + 1
  end
end

local text = embed.read(dir .. "/compiler.lua"):gsub("%f[%w_]([BV]C?_[A-Z0-9]+)%f[^%w_]", function(name)
  return tostring(value[name] or error("unknown name " .. name))
end)
embed.write(arg[1] or dir .. "/../src/compile/compile_bc.h", "lj_compile_bc", "compiler", text)
