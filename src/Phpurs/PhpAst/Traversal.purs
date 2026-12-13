-- | Structural PHP AST traversal. Optimization eligibility and resource budgets
-- | belong to the passes; choose explicitly whether to enter nested functions.
module Phpurs.PhpAst.Traversal
  ( allLocalChild
  , anyLocalChild
  , children
  , containsClosure
  , foldlLocalChildren
  , localChildren
  , mapBlocks
  , mapBranches
  , mapChildren
  , mapFunctionBodies
  ) where

import Prelude

import Data.Array as Array
import Data.Foldable (foldl)
import Data.Maybe (Maybe(..), fromMaybe)
import Phpurs.PhpAst (PhpExpr(..))

data ChildScope = AllScopes | LocalScope

-- | Direct children across all scopes, including function bodies and globals.
-- | Enumeration is structural: a match's fallback precedes its arms. This is
-- | not an evaluation-order contract.
children :: PhpExpr -> Array PhpExpr
children = childrenWithScope AllScopes

-- | Direct children inside a function body. Nested function declarations,
-- | closures and module-level assignments are opaque to this traversal.
localChildren :: PhpExpr -> Array PhpExpr
localChildren = childrenWithScope LocalScope

-- | True when any statement/expression subtree contains a PHP closure.
containsClosure :: Array PhpExpr -> Boolean
containsClosure = Array.any go
  where
  go expr = case expr of
    PhpFunction _ _ _ _ -> true
    PhpCompactFunction _ _ _ _ -> true
    _ -> Array.any go (children expr)

-- Keep this match exhaustive so new AST forms require a traversal decision.
childrenWithScope :: ChildScope -> PhpExpr -> Array PhpExpr
childrenWithScope scope = case _ of
  PhpFunction _ _ _ body -> scoped body
  PhpCompactFunction _ _ _ body -> scoped body
  PhpCompactLoop _ _ _ body -> scoped body
  PhpNativeFunction _ _ _ body -> scoped body
  PhpUncurriedFunction _ _ _ body -> scoped body
  PhpPrivateFunction _ _ _ body -> scoped body
  PhpGlobalAssign _ e -> scoped [ e ]
  PhpVar _ -> []
  PhpGlobalVar _ _ -> []
  PhpGlobalSlot _ -> []
  PhpDirectCall _ args -> args
  PhpCall fn args -> [ fn ] <> args
  PhpNamedCall _ args -> args
  PhpInt _ -> []
  PhpNumber _ -> []
  PhpString _ -> []
  PhpBoolean _ -> []
  PhpNull -> []
  PhpArray xs -> xs
  PhpAssocArray xs -> map _.value xs
  PhpPropertyAccess e _ -> [ e ]
  PhpRecordAccess e _ -> [ e ]
  PhpArrayIndex e index -> [ e, index ]
  PhpAssign _ e -> [ e ]
  PhpAssignExpr a b -> [ a, b ]
  PhpIf condition yes no -> [ condition ] <> yes <> no
  PhpMatch e cases fallback -> [ e, fallback ] <> Array.concatMap (\c -> [ c.val, c.body ]) cases
  PhpThrow e -> [ e ]
  PhpTernary condition yes no -> [ condition, yes, no ]
  PhpReturn e -> [ e ]
  PhpBinOp _ a b -> [ a, b ]
  PhpUnaryOp _ e -> [ e ]
  PhpWhile condition body -> [ condition ] <> body
  PhpTryCatch tryBody _ catchBody -> tryBody <> catchBody
  PhpContinue -> []
  PhpRaw _ -> []
  PhpUnset _ -> []
  PhpNew _ args -> args
  PhpClone e -> [ e ]
  PhpSwitch e cases fallback -> [ e ] <> Array.concatMap (\c -> c.matchCases <> c.stmts) cases <>
    fromMaybe [] fallback
  PhpGoto _ -> []
  PhpLabel _ -> []
  PhpInstanceOf e _ -> [ e ]
  where
  scoped body = case scope of
    AllScopes -> body
    LocalScope -> []

-- | Zero-allocation existential check over direct local children (does not
-- | allocate intermediate arrays and does not enter nested functions).
anyLocalChild :: (PhpExpr -> Boolean) -> PhpExpr -> Boolean
anyLocalChild p = case _ of
  PhpFunction _ _ _ _ -> false
  PhpCompactFunction _ _ _ _ -> false
  PhpCompactLoop _ _ _ _ -> false
  PhpNativeFunction _ _ _ _ -> false
  PhpUncurriedFunction _ _ _ _ -> false
  PhpPrivateFunction _ _ _ _ -> false
  PhpGlobalAssign _ _ -> false
  PhpVar _ -> false
  PhpGlobalVar _ _ -> false
  PhpGlobalSlot _ -> false
  PhpInt _ -> false
  PhpNumber _ -> false
  PhpString _ -> false
  PhpBoolean _ -> false
  PhpNull -> false
  PhpContinue -> false
  PhpRaw _ -> false
  PhpUnset _ -> false
  PhpGoto _ -> false
  PhpLabel _ -> false
  PhpDirectCall _ args -> Array.any p args
  PhpCall fn args -> p fn || Array.any p args
  PhpNamedCall _ args -> Array.any p args
  PhpArray xs -> Array.any p xs
  PhpAssocArray xs -> Array.any (\x -> p x.value) xs
  PhpPropertyAccess e _ -> p e
  PhpRecordAccess e _ -> p e
  PhpArrayIndex e index -> p e || p index
  PhpAssign _ e -> p e
  PhpAssignExpr a b -> p a || p b
  PhpIf condition yes no -> p condition || Array.any p yes || Array.any p no
  PhpMatch e cases fallback ->
    p e || p fallback || Array.any (\c -> p c.val || p c.body) cases
  PhpThrow e -> p e
  PhpTernary condition yes no -> p condition || p yes || p no
  PhpReturn e -> p e
  PhpBinOp _ a b -> p a || p b
  PhpUnaryOp _ e -> p e
  PhpWhile condition body -> p condition || Array.any p body
  PhpTryCatch tryBody _ catchBody -> Array.any p tryBody || Array.any p catchBody
  PhpNew _ args -> Array.any p args
  PhpClone e -> p e
  PhpSwitch e cases fallback ->
    p e
      || Array.any (\c -> Array.any p c.matchCases || Array.any p c.stmts) cases
      || case fallback of
        Just stmts -> Array.any p stmts
        Nothing -> false
  PhpInstanceOf e _ -> p e

-- | Zero-allocation universal check over direct local children.
allLocalChild :: (PhpExpr -> Boolean) -> PhpExpr -> Boolean
allLocalChild p expr = not (anyLocalChild (not <<< p) expr)

-- | Zero-allocation left fold over direct local children (does not allocate
-- | intermediate arrays and does not enter nested functions).
foldlLocalChildren :: forall a. (a -> PhpExpr -> a) -> a -> PhpExpr -> a
foldlLocalChildren f acc = case _ of
  PhpFunction _ _ _ _ -> acc
  PhpCompactFunction _ _ _ _ -> acc
  PhpCompactLoop _ _ _ _ -> acc
  PhpNativeFunction _ _ _ _ -> acc
  PhpUncurriedFunction _ _ _ _ -> acc
  PhpPrivateFunction _ _ _ _ -> acc
  PhpGlobalAssign _ _ -> acc
  PhpVar _ -> acc
  PhpGlobalVar _ _ -> acc
  PhpGlobalSlot _ -> acc
  PhpInt _ -> acc
  PhpNumber _ -> acc
  PhpString _ -> acc
  PhpBoolean _ -> acc
  PhpNull -> acc
  PhpContinue -> acc
  PhpRaw _ -> acc
  PhpUnset _ -> acc
  PhpGoto _ -> acc
  PhpLabel _ -> acc
  PhpDirectCall _ args -> foldl f acc args
  PhpCall fn args -> foldl f (f acc fn) args
  PhpNamedCall _ args -> foldl f acc args
  PhpArray xs -> foldl f acc xs
  PhpAssocArray xs -> foldl (\a x -> f a x.value) acc xs
  PhpPropertyAccess e _ -> f acc e
  PhpRecordAccess e _ -> f acc e
  PhpArrayIndex e index -> f (f acc e) index
  PhpAssign _ e -> f acc e
  PhpAssignExpr a b -> f (f acc a) b
  PhpIf condition yes no -> foldl f (foldl f (f acc condition) yes) no
  PhpMatch e cases fallback ->
    foldl (\a c -> f (f a c.val) c.body) (f (f acc e) fallback) cases
  PhpThrow e -> f acc e
  PhpTernary condition yes no -> f (f (f acc condition) yes) no
  PhpReturn e -> f acc e
  PhpBinOp _ a b -> f (f acc a) b
  PhpUnaryOp _ e -> f acc e
  PhpWhile condition body -> foldl f (f acc condition) body
  PhpTryCatch tryBody _ catchBody -> foldl f (foldl f acc tryBody) catchBody
  PhpNew _ args -> foldl f acc args
  PhpClone e -> f acc e
  PhpSwitch e cases fallback ->
    let
      acc1 = foldl (\a c -> foldl f (foldl f a c.matchCases) c.stmts) (f acc e) cases
    in
      case fallback of
        Just stmts -> foldl f acc1 stmts
        Nothing -> acc1
  PhpInstanceOf e _ -> f acc e

-- | Map every direct child, including function bodies. The caller controls
-- | recursion; binding names, captures and signatures are retained verbatim.
mapChildren :: (PhpExpr -> PhpExpr) -> PhpExpr -> PhpExpr
mapChildren f = case _ of
  PhpFunction caps args ret body -> PhpFunction caps args ret (map f body)
  PhpCompactFunction caps args ret body -> PhpCompactFunction caps args ret (map f body)
  PhpCompactLoop name args ret body -> PhpCompactLoop name args ret (map f body)
  PhpNativeFunction name args ret body -> PhpNativeFunction name args ret (map f body)
  PhpUncurriedFunction name args ret body -> PhpUncurriedFunction name args ret (map f body)
  PhpPrivateFunction name args ret body -> PhpPrivateFunction name args ret (map f body)
  PhpGlobalAssign name e -> PhpGlobalAssign name (f e)
  leaf@(PhpVar _) -> leaf
  leaf@(PhpGlobalVar _ _) -> leaf
  leaf@(PhpGlobalSlot _) -> leaf
  PhpDirectCall name args -> PhpDirectCall name (map f args)
  PhpCall e args -> PhpCall (f e) (map f args)
  PhpNamedCall name args -> PhpNamedCall name (map f args)
  leaf@(PhpInt _) -> leaf
  leaf@(PhpNumber _) -> leaf
  leaf@(PhpString _) -> leaf
  leaf@(PhpBoolean _) -> leaf
  leaf@PhpNull -> leaf
  PhpArray xs -> PhpArray (map f xs)
  PhpAssocArray xs -> PhpAssocArray (map (\x -> x { value = f x.value }) xs)
  PhpPropertyAccess e key -> PhpPropertyAccess (f e) key
  PhpRecordAccess e key -> PhpRecordAccess (f e) key
  PhpArrayIndex e index -> PhpArrayIndex (f e) (f index)
  PhpAssign name e -> PhpAssign name (f e)
  PhpAssignExpr a b -> PhpAssignExpr (f a) (f b)
  PhpIf condition yes no -> PhpIf (f condition) (map f yes) (map f no)
  PhpMatch e cases fallback -> PhpMatch (f e) (map (\c -> { val: f c.val, body: f c.body }) cases)
    (f fallback)
  PhpThrow e -> PhpThrow (f e)
  PhpTernary condition yes no -> PhpTernary (f condition) (f yes) (f no)
  PhpReturn e -> PhpReturn (f e)
  PhpBinOp op a b -> PhpBinOp op (f a) (f b)
  PhpUnaryOp op e -> PhpUnaryOp op (f e)
  PhpWhile condition body -> PhpWhile (f condition) (map f body)
  PhpTryCatch tryBody errVar catchBody -> PhpTryCatch (map f tryBody) errVar (map f catchBody)
  leaf@PhpContinue -> leaf
  leaf@(PhpRaw _) -> leaf
  leaf@(PhpUnset _) -> leaf
  PhpNew name args -> PhpNew name (map f args)
  PhpClone e -> PhpClone (f e)
  PhpSwitch e cases fallback -> PhpSwitch (f e)
    (map (\c -> { matchCases: map f c.matchCases, stmts: map f c.stmts }) cases)
    (map (map f) fallback)
  leaf@(PhpGoto _) -> leaf
  leaf@(PhpLabel _) -> leaf
  PhpInstanceOf e name -> PhpInstanceOf (f e) name

-- | Rewrite branch statement lists in the current scope, retaining conditions
-- | and switch labels. Loop bodies are handled separately by mapBlocks.
mapBranches :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapBranches f = case _ of
  PhpIf condition yes no -> PhpIf condition (f yes) (f no)
  PhpTryCatch tryBody errVar catchBody -> PhpTryCatch (f tryBody) errVar (f catchBody)
  PhpSwitch e cases fallback -> PhpSwitch e (map (\c -> c { stmts = f c.stmts }) cases)
    (map f fallback)
  e -> e

-- | Rewrite branch and loop statement lists, without entering nested functions.
mapBlocks :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapBlocks f = case _ of
  PhpWhile condition body -> PhpWhile condition (f body)
  e -> mapBranches f e

-- | Apply a statement-block transformer to every function body in a declaration
-- | (top-level function declarations and nested closures inside their bodies).
mapFunctionBodies :: (Array PhpExpr -> Array PhpExpr) -> PhpExpr -> PhpExpr
mapFunctionBodies transform = goExpr
  where
  goBody stmts = transform (map goExpr stmts)
  goExpr = case _ of
    PhpNativeFunction name params ret body -> PhpNativeFunction name params ret (goBody body)
    PhpUncurriedFunction name params ret body -> PhpUncurriedFunction name params ret (goBody body)
    PhpPrivateFunction name params ret body -> PhpPrivateFunction name params ret (goBody body)
    PhpCompactLoop name params ret body -> PhpCompactLoop name params ret (goBody body)
    PhpFunction caps params ret body -> PhpFunction caps params ret (goBody body)
    PhpCompactFunction caps params ret body -> PhpCompactFunction caps params ret (goBody body)
    other -> mapChildren goExpr other
