fn first_square_over(limit: i32) -> i32 {
    let mut i = 0;
    loop {
        i += 1;
        if i * i > limit {
            return i;
        }
    }
}

fn main() {
    println!("{}", first_square_over(50));
}
