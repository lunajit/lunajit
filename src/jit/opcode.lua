
local Op = {
	MOVE = 0, LOADK = 1, GETTAB = 2, SETTAB = 3, GETFIELD = 4, SETFIELD = 5,
	NEWTAB = 6, LEN = 7,
	NOT = 8, UNM = 9, BNOT = 10,
	ADD = 11, SUB = 12, MUL = 13, DIV = 14, IDIV = 15, MOD = 16, POW = 17,
	BAND = 18, BOR = 19, BXOR = 20, SHL = 21, SHR = 22, SAR = 23,
	CONCAT = 24, EQ = 25, LT = 26, LE = 27, JMP = 28, JF = 29, CALL = 30, RET = 31,
	CLOSURE = 32, GETUPV = 33, SETUPV = 34, CLOSE = 35, VARARG = 36, SETLIST = 37,
	FPREP = 38, FLOOP = 39,
	ADDK = 40, SUBK = 41, MULK = 42,
	FFLOOP = 43,
	MODK = 44,
	SELF = 45,
	SETLISTK = 46,
	NEWREC = 47,
	EQK = 48, LTK = 49, LEK = 50,
	TFORCALL = 51, JNIL = 52,
	GETUPVSELF = 53, GETUPV2 = 54, JT = 55, MOVE2 = 56,
	CALLG = 57, CALL1 = 58, GETUPVFIELD = 59,
	CALLG1 = 60, CALLU = 61, CALLU1SUB = 62, SELFCALL1 = 63,
	MODKADDK = 64, MULKMODK = 65, EQKJF = 66, ADDLOOP = 67, TYPEEQ = 68,
	TABADD = 69, LTKJF = 70, LEKJF = 71, MULSETTAB = 72, GETFIELD2 = 73,
	MULSETTABLOOP = 74, TABADDLOOP = 75, MULKMODADDLOOP = 76,
	UPVADD = 77, FIELDADD = 78, FIELDMUL = 79, NEWTAB2 = 80, CALL0 = 81,
}

local NAMES = {}
for name, code in pairs(Op) do NAMES[code] = name end

local WIDE = { [Op.LOADK] = true, [Op.JMP] = true, [Op.JF] = true, [Op.CLOSURE] = true,
               [Op.FPREP] = true, [Op.FLOOP] = true, [Op.FFLOOP] = true,
               [Op.JNIL] = true, [Op.JT] = true }
local SIGNED = { [Op.JMP] = true, [Op.JF] = true, [Op.FPREP] = true, [Op.FLOOP] = true,
                 [Op.FFLOOP] = true, [Op.JNIL] = true, [Op.JT] = true }
-- Ops that carry a signed *byte* branch in the c field instead of a 16-bit
-- word in b: the decoder sign-extends it, and the analysis/emit code sees a
-- normal signed offset.
local SIGNED_C = { [Op.EQKJF] = true, [Op.ADDLOOP] = true,
                   [Op.LTKJF] = true, [Op.LEKJF] = true }

local DST = {
	[Op.MOVE] = true, [Op.LOADK] = true, [Op.GETTAB] = true, [Op.GETFIELD] = true,
	[Op.SELF] = true, [Op.SETLISTK] = true, [Op.NEWREC] = true, [Op.NEWTAB] = true,
	[Op.LEN] = true, [Op.NOT] = true, [Op.UNM] = true, [Op.BNOT] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true, [Op.MODK] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.CONCAT] = true, [Op.EQ] = true, [Op.LT] = true, [Op.LE] = true,
	[Op.EQK] = true, [Op.LTK] = true, [Op.LEK] = true,
	[Op.CALL] = true, [Op.CLOSURE] = true, [Op.GETUPV] = true, [Op.VARARG] = true,
	[Op.FPREP] = true, [Op.FLOOP] = true, [Op.FFLOOP] = true,
	[Op.GETUPVSELF] = true, [Op.GETUPV2] = true, [Op.JT] = true, [Op.MOVE2] = true,
	[Op.CALLG1] = true, [Op.CALLU] = true, [Op.CALLU1SUB] = true, [Op.SELFCALL1] = true,
}

return { Op = Op, NAMES = NAMES, WIDE = WIDE, SIGNED = SIGNED, SIGNED_C = SIGNED_C,
         DST = DST }
