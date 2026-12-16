fn fib(n: u64) -> u64 {
    if n < 2 { n } else { fib(n - 1) + fib(n - 2) }
}

fn fact(n: i64) -> i64 {
    if n == 0 {
        1
    } else {
        n * fact(n - 1)
    }
}

fn count(n: i32) -> i32 {
    if n == 0 { 0 } else { 1 + count(n - 1) }
}

fn even(n: u64) -> bool {
    if n == 0 { true } else { odd(n - 1) }
}

fn odd(n: u64) -> bool {
    if n == 0 { false } else { even(n - 1) }
}

fn main() {
    println!("{}", fib(20));
    println!("{}", fact(20));
    println!("{}", count(10000));
    println!("{}", even(101));
}
