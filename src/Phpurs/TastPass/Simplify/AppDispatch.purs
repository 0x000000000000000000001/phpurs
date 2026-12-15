-- | Special-application and record-let lowering dispatch for `Phpurs.TastPass.Simplify`.
module Phpurs.TastPass.Simplify.AppDispatch
  ( lowerSpecialApp
  , stepRecordLet
  ) where

import Data.Maybe (Maybe(..))
import Phpurs.TastPass.Simplify.Algebra
  ( tryEtaExpandFoldCallback
  , tryFoldStringLen
  , tryLowerCoerce
  , tryLowerConst
  )
import Phpurs.TastPass.Simplify.Compose (tryLowerCompose)
import Phpurs.TastPass.Simplify.DataElim
  ( tryElimRecordLet
  , tryInlineAtomicRecordLet
  , tryProjectEscapingRecordLet
  )
import Phpurs.TastPass.Simplify.Effects (tryLowerEffectRef, tryLowerTransformerDict)
import Phpurs.TastPass.Simplify.Lazy (tryLowerForceDefer)
import Phpurs.TastPass.Simplify.RecordBuilder
  ( tryFoldRecordBuilderCall
  , tryForwardRecordBuilderLet
  )
import Phpurs.TastPass.Simplify.Support (SimplifyCtx)
import PureScript.Backend.Optimizer.CoreFn (Ident, ModuleName)
import PureScript.Backend.Optimizer.Semantics (NeutralExpr)
import PureScript.Backend.Optimizer.Syntax (Level)

-- | Lazily try each specialized call-site lowering rule in priority order.
lowerSpecialApp :: SimplifyCtx -> NeutralExpr -> Maybe NeutralExpr
lowerSpecialApp ctx expr = case tryLowerEffectRef expr of
  Just r -> Just r
  Nothing -> case tryLowerTransformerDict expr of
    Just r -> Just r
    Nothing -> case tryFoldRecordBuilderCall ctx.modName expr of
      Just r -> Just r
      Nothing -> case tryLowerCoerce ctx.modName expr of
        Just r -> Just r
        Nothing -> case tryFoldStringLen ctx.modName expr of
          Just r -> Just r
          Nothing -> case tryLowerForceDefer expr of
            Just r -> Just r
            Nothing -> case tryLowerConst expr of
              Just r -> Just r
              Nothing -> case tryLowerCompose ctx.modName expr of
                Just r -> Just r
                Nothing -> tryEtaExpandFoldCallback expr

-- | Lazily try record-literal `Let` rewrites in priority order.
stepRecordLet
  :: ModuleName -> Maybe Ident -> Level -> NeutralExpr -> NeutralExpr -> Maybe NeutralExpr
stepRecordLet modName ident lvl val body = case tryElimRecordLet lvl val body of
  Just r -> Just r
  Nothing -> case tryForwardRecordBuilderLet modName lvl val body of
    Just r -> Just r
    Nothing -> case tryProjectEscapingRecordLet ident lvl val body of
      Just r -> Just r
      Nothing -> tryInlineAtomicRecordLet lvl val body
