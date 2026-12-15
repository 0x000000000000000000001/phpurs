-- | Lazy slot emission (loop-local, global-backed, and static) for `HoistCafs`.
module Phpurs.PhpPass.HoistCafs.Slots
  ( HoistState
  , emitClosureHoist
  , emitLoopHoist
  , emitStaticHoist
  ) where

import Prelude

import Control.Monad.State (State, modify_)
import Data.Set (Set)
import Data.Set as Set
import Data.Tuple (Tuple(..))
import Phpurs.PhpAst (PhpExpr(..))
import Phpurs.PhpPass.HoistCafs.Eligibility
  ( PurityEnv
  , emptyPurityEnv
  , isNonNullResult
  , isPureClosed
  )

type HoistState =
  { nsPrefix :: String
  , purity :: PurityEnv
  , inClosure :: Boolean
  , nextId :: Int
  , nextGlobalId :: Int
  , loopInits :: Array PhpExpr
  , immutableLocals :: Set String
  , cafLocals :: Set String
  , inLoop :: Boolean
  , activeLoopLabels :: Set String
  }

emitLoopHoist
  :: HoistState
  -> Int
  -> String
  -> String
  -> PhpExpr
  -> Int
  -> State HoistState (Tuple PhpExpr (Array PhpExpr))
emitLoopHoist st idx varName flagName expr' gidAfterNested = do
  let
    useGlobalBacking = st.inClosure && isPureClosed (emptyPurityEnv []) Set.empty expr'
    gKey = "__phpurs_caf_" <> st.nsPrefix <> "_" <> show gidAfterNested
    nextGid = if useGlobalBacking then gidAfterNested + 1 else gidAfterNested
    nonNull = isNonNullResult expr'
  modify_ \s ->
    s
      { nextId = idx + 1
      , nextGlobalId = nextGid
      , loopInits = s.loopInits
          <>
            ( if nonNull then [ PhpAssign varName PhpNull ]
              else [ PhpAssign varName PhpNull, PhpAssign flagName (PhpBoolean false) ]
            )
      }
  let
    fillStmts =
      if useGlobalBacking then globalLazyInit varName gKey expr'
      else [ PhpAssign varName expr' ]
    lazyInit =
      if nonNull then
        [ PhpIf (PhpBinOp "===" (PhpVar varName) PhpNull) fillStmts [] ]
      else
        [ PhpIf (PhpUnaryOp "!" (PhpVar flagName))
            (fillStmts <> [ PhpAssign flagName (PhpBoolean true) ])
            []
        ]
  pure (Tuple (PhpVar varName) lazyInit)

emitClosureHoist
  :: HoistState
  -> Int
  -> String
  -> PhpExpr
  -> Int
  -> State HoistState (Tuple PhpExpr (Array PhpExpr))
emitClosureHoist st idx varName expr' gidAfterNested = do
  let gKey = "__phpurs_caf_" <> st.nsPrefix <> "_" <> show gidAfterNested
  modify_ \s -> s { nextId = idx + 1, nextGlobalId = gidAfterNested + 1 }
  pure (Tuple (PhpVar varName) (globalLazyInit varName gKey expr'))

emitStaticHoist
  :: Int
  -> String
  -> String
  -> PhpExpr
  -> Int
  -> State HoistState (Tuple PhpExpr (Array PhpExpr))
emitStaticHoist idx varName flagName expr' gidAfterNested = do
  modify_ \s -> s { nextId = idx + 1, nextGlobalId = gidAfterNested }
  let
    lazyInit =
      if isNonNullResult expr' then
        [ PhpRaw ("static $" <> varName <> " = null")
        , PhpIf (PhpBinOp "===" (PhpVar varName) PhpNull)
            [ PhpAssign varName expr' ]
            []
        ]
      else
        [ PhpRaw ("static $" <> varName <> " = null")
        , PhpRaw ("static $" <> flagName <> " = false")
        , PhpIf (PhpUnaryOp "!" (PhpVar flagName))
            [ PhpAssign varName expr', PhpAssign flagName (PhpBoolean true) ]
            []
        ]
  pure (Tuple (PhpVar varName) lazyInit)

globalLazyInit :: String -> String -> PhpExpr -> Array PhpExpr
globalLazyInit varName gKey expr =
  let
    slot = PhpGlobalSlot gKey
    nonNull = isNonNullResult expr
    missingCond =
      if nonNull then
        PhpBinOp "===" (PhpVar varName) PhpNull
      else
        PhpBinOp "&&"
          (PhpBinOp "===" (PhpVar varName) PhpNull)
          (PhpUnaryOp "!" (PhpNamedCall "\\array_key_exists" [ PhpString gKey, PhpVar "GLOBALS" ]))
  in
    [ PhpAssign varName (PhpBinOp "??" slot PhpNull)
    , PhpIf missingCond
        [ PhpAssign varName expr
        , PhpAssignExpr slot (PhpVar varName)
        ]
        []
    ]
