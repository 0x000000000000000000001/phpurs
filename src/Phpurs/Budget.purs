-- | Shared work bounds and allocation capacities. Pass bounds are safety valves,
-- | not performance tuning knobs; change them with a boundary test and a decision
-- | in `docs/decisions/`. Initial capacities do not limit admitted source programs.
module Phpurs.Budget
  ( adtSwitchMinArms
  , arrayRefsMaxCarrierDistance
  , asciiLimit
  , attempts
  , boundedDepth
  , boundedWidth
  , cafHoistMinNodes
  , caseOfCaseMaxAlts
  , caseOfCaseMaxArms
  , caseOfCaseMaxNodes
  , compactBodyNodes
  , compactCaptures
  , compositionNodes
  , constructorWidth
  , copyDepth
  , copyNodes
  , copyWidth
  , daemonMaxEagerImpls
  , daemonMaxWarmImpls
  , daemonMaxWorkspaces
  , daemonTipThresholdMs
  , dataDecls
  , effectDirectExportMaxNodes
  , effectDirectFixpointRounds
  , effectDirectInlineMaxCalls
  , effectDirectInlineMaxNodes
  , endoChainMaxSteps
  , endoMaxArity
  , genericMaxDepth
  , groupBindings
  , identityDepth
  , identityNodes
  , identityWidth
  , inferDepth
  , inlineBody
  , inlineCaller
  , inputNodes
  , int32MaxFloat
  , int32SafeMulBound
  , joinPointMaxNodes
  , joinPointMaxUses
  , letRecLiftMaxFvs
  , letRecLiftMaxParams
  , letRecLiftMaxRounds
  , levelBound
  , listLayoutMaxCtors
  , moduleBindings
  , partialHofMaxNodes
  , partialHofMaxParams
  , partialHofMaxSpecializations
  , progressionSieveLimit
  , proofNodes
  , regionDataDecls
  , regionNodes
  , returnUnboxMaxFields
  , returnUnboxMinFields
  , scalarizeMaxLeafPaths
  , scanNodes
  , simplifyDepth
  , simplifyMaxRounds
  , sizeDepth
  , sizeWidth
  , smallInlineMaxNodes
  , smallInlineMaxUses
  , stArrayPushLiteralMax
  , stateFuel
  , successorNodes
  , tailInlineCleanRounds
  , tailInlineSettleRounds
  , typeMemoCapacity
  , watchPollIntervalMs
  , workerLimit
  ) where

-- | Minimum consecutive `instanceof` ADT arms to emit `switch ($x::class)`.
adtSwitchMinArms :: Int
adtSwitchMinArms = 4

-- | Binding groups a pass may inspect in a module.
moduleBindings :: Int
moduleBindings = 256

-- | Bindings allowed in a single group.
groupBindings :: Int
groupBindings = 64

-- | Expressions above this size are left untouched.
scanNodes :: Int
scanNodes = 8192

-- | Rewrite steps a pass may take per module.
stateFuel :: Int
stateFuel = 32768

-- | Private copies or workers a pass may create.
workerLimit :: Int
workerLimit = 32

-- | Nodes inspected while proving a builder, fold or worker shape.
proofNodes :: Int
proofNodes = 1024

-- | Data declarations admitted by the callback passes.
dataDecls :: Int
dataDecls = 128

-- | Data declarations admitted by enum-region analysis.
regionDataDecls :: Int
regionDataDecls = 64

-- | Nodes admitted by enum-region analysis (its own counter).
regionNodes :: Int
regionNodes = 8192

-- | Constructor and field width admitted by enum-region analysis.
constructorWidth :: Int
constructorWidth = 64

-- | Inference depth inside an enum region.
inferDepth :: Int
inferDepth = 128

-- | Layout attempts per module in enum-region analysis.
attempts :: Int
attempts = 64

-- | Nodes admitted when inspecting a producer input.
inputNodes :: Int
inputNodes = 128

-- | Nodes admitted when proving a successor chain.
successorNodes :: Int
successorNodes = 512

-- | Nodes admitted when proving a composition.
compositionNodes :: Int
compositionNodes = 512

-- | Statements inspected while compacting a loop body.
compactBodyNodes :: Int
compactBodyNodes = 4096

-- | Captures tracked while compacting a loop body.
compactCaptures :: Int
compactCaptures = 64

-- | Nodes, depth and width admitted by the copy-cleanup scan.
copyNodes :: Int
copyNodes = 8192

copyDepth :: Int
copyDepth = 128

copyWidth :: Int
copyWidth = 512

-- | Nodes, depth and constructor width admitted by nullable layout analysis.
identityNodes :: Int
identityNodes = 131072

identityDepth :: Int
identityDepth = 256

identityWidth :: Int
identityWidth = 8192

-- | Bodies and callers admitted by terminal inlining.
inlineBody :: Int
inlineBody = 1536

inlineCaller :: Int
inlineCaller = 3072

-- | Depth and immediate width admitted by the shared `bounded` check.
boundedDepth :: Int
boundedDepth = 96

boundedWidth :: Int
boundedWidth = 64

-- | Depth and immediate width admitted by the enum-region size counter.
sizeDepth :: Int
sizeDepth = 128

sizeWidth :: Int
sizeWidth = 64

-- | Level bound used by the partial-binding encoding checks.
levelBound :: Int
levelBound = 8192

-- | Initial capacity of the per-module Mu type memo; it grows as needed.
typeMemoCapacity :: Int
typeMemoCapacity = 256

-- | Exclusive upper bound of 7-bit ASCII byte values for UTF-8 fast paths.
asciiLimit :: Int
asciiLimit = 128

-- | Safe absolute factor bound (`2^22`) whose product stays exact in IEEE-754 float64.
int32SafeMulBound :: Int
int32SafeMulBound = 4194304

-- | Maximum signed 32-bit integer as a float, used to check overflow-free int32 products.
int32MaxFloat :: Number
int32MaxFloat = 2147483647.0

-- | Maximum simplification recursion depth per binding in `Phpurs.TastPass.Simplify`.
simplifyDepth :: Int
simplifyDepth = 64

-- | Polling cadence in milliseconds for foreground `--watch` file checks.
watchPollIntervalMs :: Int
watchPollIntervalMs = 150

-- | Maximum number of cached workspaces retained in RAM by the build daemon.
daemonMaxWorkspaces :: Int
daemonMaxWorkspaces = 4

-- | Maximum freshly built modules whose full `BackendImplementations` are kept
-- | eagerly in RAM (avoids retaining hundreds of cold-build ASTs in the daemon).
daemonMaxEagerImpls :: Int
daemonMaxEagerImpls = 8

-- | Soft cap on per-workspace `BackendImplementations` retained in daemon RAM.
daemonMaxWarmImpls :: Int
daemonMaxWarmImpls = 200

-- | Minimum non-daemon build duration in milliseconds before showing the TTY daemon tip.
daemonTipThresholdMs :: Number
daemonTipThresholdMs = 250.0

-- | Maximum free variables and total arity for lambda-lifting local `LetRec` workers.
letRecLiftMaxFvs :: Int
letRecLiftMaxFvs = 8

letRecLiftMaxParams :: Int
letRecLiftMaxParams = 16

-- | Bounds for beta-reducing non-recursive local join-point lambdas in `Simplify`.
joinPointMaxUses :: Int
joinPointMaxUses = 3

joinPointMaxNodes :: Int
joinPointMaxNodes = 48

-- | Bounds for statement-level leaf inlining and cross-module export in `PhpPass.EffectDirect`.
effectDirectInlineMaxNodes :: Int
effectDirectInlineMaxNodes = 72

effectDirectInlineMaxCalls :: Int
effectDirectInlineMaxCalls = 32

effectDirectExportMaxNodes :: Int
effectDirectExportMaxNodes = 256

effectDirectFixpointRounds :: Int
effectDirectFixpointRounds = 6

-- | Maximum upper bound for array-marked progression sieve fusion (`1 Mi` bools).
progressionSieveLimit :: Int
progressionSieveLimit = 1048576

-- | Maximum body node count for specializing top-level partial/HOF applications.
partialHofMaxNodes :: Int
partialHofMaxNodes = 64

-- | Maximum parameters and generated specializations in `TastPass.Simplify.PartialHof`.
partialHofMaxParams :: Int
partialHofMaxParams = 6

partialHofMaxSpecializations :: Int
partialHofMaxSpecializations = 16

-- | Bounds for counted endomorphism discovery and fusion.
endoMaxArity :: Int
endoMaxArity = 32

endoChainMaxSteps :: Int
endoChainMaxSteps = 16

-- | Maximum constructors admitted by `TastPass.ListFusion.Layout`.
listLayoutMaxCtors :: Int
listLayoutMaxCtors = 32

-- | Maximum recursion depth for generic representation deforestation.
genericMaxDepth :: Int
genericMaxDepth = 32

-- | Maximum fixpoint rounds for `TastPass.LetRecLift` and `TastPass.Simplify`.
letRecLiftMaxRounds :: Int
letRecLiftMaxRounds = 6

simplifyMaxRounds :: Int
simplifyMaxRounds = 3

-- | Bounds for case-of-case commuting in `TastPass.Simplify`.
caseOfCaseMaxArms :: Int
caseOfCaseMaxArms = 3

caseOfCaseMaxNodes :: Int
caseOfCaseMaxNodes = 18

caseOfCaseMaxAlts :: Int
caseOfCaseMaxAlts = 8

-- | Bounds for small pure local binding inlining in `TastPass.Simplify.Inline`.
smallInlineMaxUses :: Int
smallInlineMaxUses = 3

smallInlineMaxNodes :: Int
smallInlineMaxNodes = 45

-- | Maximum literal array length lowered to variadic `\array_push` in `STArrayOps`.
stArrayPushLiteralMax :: Int
stArrayPushLiteralMax = 32

-- | Maximum leaf paths scalarized per TCO record accumulator.
scalarizeMaxLeafPaths :: Int
scalarizeMaxLeafPaths = 16

-- | Minimum and maximum struct fields eligible for return-value unboxing.
returnUnboxMinFields :: Int
returnUnboxMinFields = 2

returnUnboxMaxFields :: Int
returnUnboxMaxFields = 4

-- | Minimum AST node count for hoisting a pure expression into a CAF slot.
cafHoistMinNodes :: Int
cafHoistMinNodes = 4

-- | Maximum statement distance between a carrier assignment and its reuse site.
arrayRefsMaxCarrierDistance :: Int
arrayRefsMaxCarrierDistance = 3

-- | Fixpoint settle and cleanup round caps in `PhpPass.TailInline.Rewrite`.
tailInlineSettleRounds :: Int
tailInlineSettleRounds = 16

tailInlineCleanRounds :: Int
tailInlineCleanRounds = 4
