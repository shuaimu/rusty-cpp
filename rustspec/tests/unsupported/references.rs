fn get(x: &i32) -> i32 {
    *x
}

fn main() {
    let a = 5;
    println!("{}", get(&a));
}
