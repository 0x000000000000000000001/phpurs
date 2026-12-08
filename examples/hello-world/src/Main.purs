module Main where

foreign import data Effect :: Type -> Type
data Unit = Unit

-- Pure PureScript ADT and tail-recursive loop (compiled to typed PHP 8)
data Greeting = Hello String

message :: Greeting -> String
message (Hello target) = target

fib :: Int -> Int
fib n = go n 0 1
  where
  go 0 a _ = a
  go k a b = go (subInt k 1) b (addInt a b)

-- Ordinary PHP 8 FFI implemented in src/Main.php (zero runtime boilerplate)
foreign import addInt :: Int -> Int -> Int
foreign import subInt :: Int -> Int -> Int
foreign import printReport :: String -> Int -> Effect Unit

main :: Effect Unit
main = printReport (message (Hello "Hello from phpurs!")) (fib 35)
