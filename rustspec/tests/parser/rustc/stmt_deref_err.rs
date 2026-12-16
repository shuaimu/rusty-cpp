fn f(b: Box<i32>) -> i32 {
    if true { 1 } else { 2 } * b
}

fn main() {
    println!("{}", f(Box::new(3)));
}
