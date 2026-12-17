fn f(x: i32) -> i32 {
    println!("{}", x);
    x
}

fn main() {
    for i in f(1)..f(4) {
        println!("{}", i * 10);
    }
    let mut n: u8 = 2;
    for i in 0..n {
        n += 5;
        println!("{}", i);
    }
    println!("{}", n);
}
